import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OCRCacheTests {
    private typealias Limits = OCRCachePolicy

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let first = String(repeating: "a", count: Limits.digestLength)
        let second = String(repeating: "b", count: Limits.digestLength)
        let third = String(repeating: "c", count: Limits.digestLength)
        var root: URL { home.appending(path: Limits.folder, directoryHint: .isDirectory) }
        func url(_ digest: String) -> URL { root.appending(path: digest + Limits.suffix) }
        func record(_ digest: String, text: String = "纸屿 123") throws -> OCRRecord {
            try OCRRecord(digest: digest, kind: .pdf, pageCount: 3,
                          pages: [.init(number: 2, text: text), .init(number: 3, text: "完成记录")])
        }

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        }
        func cleanup() { try? FileManager.default.removeItem(at: home) }
        func contents() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() }
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
    }

    @Test func privatePersistenceSurvivesRestartAndDoesNotDuplicateEmptyResults() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = OCRCache(home: f.home)
        #expect(try await cache.load(retaining: [f.first]).isEmpty)
        try await cache.clear()
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        let first = try f.record(f.first)
        let empty = try OCRRecord(digest: f.second, kind: .image, pageCount: 1, pages: [])
        try await cache.store(first)
        let path = f.url(f.first)
        let original = try Data(contentsOf: path)
        try await cache.store(empty)
        try await cache.store(empty)
        #expect(try f.mode(f.root) == 0o700)
        #expect(try f.mode(path) == 0o600)
        #expect(try Data(contentsOf: path) == original)
        #expect(try f.contents().count == 2)
        let reboot = OCRCache(home: f.home)
        let retained = try await reboot.load(retaining: [f.first, f.second])
        #expect(retained == [f.first: first, f.second: empty])
        let revised = try f.record(f.first, text: "重新识别")
        try await reboot.store(revised)
        #expect(try await cache.load(retaining: [f.first, f.second])[f.first] == revised)
        #expect(try f.contents().count == 2)
    }

    @Test func removePruneAndClearOnlyManageRecognizedFilenames() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = OCRCache(home: f.home)
        for digest in [f.first, f.second, f.third] { try await cache.store(f.record(digest)) }
        let another = f.root.appending(path: "另一个文件")
        let untouched = Data("私有数据".utf8)
        try untouched.write(to: another)
        let pending = f.root.appending(path: Limits.staging + UUID().uuidString)
        try untouched.write(to: pending)
        let records = try await cache.load(retaining: [f.first, f.third])
        #expect(Set(records.keys) == [f.first, f.third])
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(!FileManager.default.fileExists(atPath: f.url(f.second).path))
        try await cache.remove([f.first, f.second])
        #expect(try await cache.load(retaining: [f.third]).count == 1)
        try await cache.clear()
        #expect(try f.contents() == [another.lastPathComponent])
        #expect(try Data(contentsOf: another) == untouched)
    }

    @Test func malformedDigestsAndCancellationDoNotDeleteValidRecords() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = OCRCache(home: f.home)
        let valid = try f.record(f.first)
        try await cache.store(valid)
        for invalid in ["", "../other", f.first.uppercased(), f.first + "a", String(repeating: "g", count: Limits.digestLength)] {
            await #expect(throws: Problem.self) { try await cache.remove([f.first, invalid]) }
            await #expect(throws: Problem.self) { try await cache.load(retaining: [invalid]) }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await cache.clear()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await cache.load(retaining: [f.first])[f.first] == valid)
    }

    @Test func malformedTamperedStaleOrOversizedEntriesAreDisposable() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = OCRCache(home: f.home)
        let first = try f.record(f.first)
        let other = try f.record(f.second)
        try await cache.store(first)
        try await cache.store(other)
        let source = f.url(f.first)
        let valid = try String(contentsOf: source, encoding: .utf8)
        let old = valid.replacingOccurrences(of: "\"version\":\(OCRRecord.version)", with: "\"version\":0")
        #expect(old != valid)
        let contents = [Data(), Data("{}".utf8), Data(valid.replacingOccurrences(of: "123", with: "234").utf8),
                        Data(old.utf8), Data((valid + " ").utf8), try Data(contentsOf: f.url(f.second))]
        for data in contents {
            try data.write(to: source)
            let result = try await cache.load(retaining: [f.first, f.second])
            #expect(result == [f.second: other])
            #expect(!FileManager.default.fileExists(atPath: source.path))
            try await cache.store(first)
        }
        let large = try FileHandle(forWritingTo: source)
        try large.truncate(atOffset: UInt64(Limits.maxFile + 1))
        try large.close()
        #expect(try await cache.load(retaining: [f.first, f.second]) == [f.second: other])
        try await cache.store(first)
        #expect(try await cache.load(retaining: [f.first, f.second])[f.first] == first)
    }

    @Test func symbolicDirectoriesAndLinkedFilesNeverExposeOrModifyTheirTargets() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let fs = FileManager.default
        let cache = OCRCache(home: f.home)
        let first = try f.record(f.first)
        try fs.createSymbolicLink(at: f.root, withDestinationURL: f.home)
        await #expect(throws: Problem.self) { try await cache.store(first) }
        await #expect(throws: Problem.self) { try await cache.load(retaining: [f.first]) }
        await #expect(throws: Problem.self) { try await cache.clear() }
        try fs.removeItem(at: f.root)
        try await cache.store(first)
        let path = f.url(f.first)
        let outside = f.home.appending(path: "保留文件")
        let original = try Data(contentsOf: path)
        try fs.moveItem(at: path, to: outside)
        for symbolic in [true, false] {
            if symbolic { try fs.createSymbolicLink(at: path, withDestinationURL: outside) }
            else { try fs.linkItem(at: outside, to: path) }
            #expect(try await cache.load(retaining: [f.first]).isEmpty)
            await #expect(throws: Problem.self) { try await cache.store(first) }
            await #expect(throws: Problem.self) { try await cache.remove([f.first]) }
            await #expect(throws: Problem.self) { try await cache.clear() }
            #expect(try Data(contentsOf: outside) == original)
            try fs.removeItem(at: path)
        }
    }

    @Test func privateHomeAndRecordPermissionsAreRequired() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let fs = FileManager.default
        let record = try f.record(f.first)
        let alias = f.home.appending(path: "替身")
        try fs.createSymbolicLink(at: alias, withDestinationURL: f.home)
        let redirected = OCRCache(home: alias)
        await #expect(throws: Problem.self) { try await redirected.store(record) }
        #expect(!fs.fileExists(atPath: f.root.path))
        let cache = OCRCache(home: f.home)
        try await cache.store(record)
        try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.url(f.first).path)
        #expect(try await cache.load(retaining: [f.first]).isEmpty)
        try await cache.store(record)
        try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.path)
        await #expect(throws: Problem.self) { try await cache.load(retaining: [f.first]) }
        await #expect(throws: Problem.self) { try await cache.store(record) }
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.root.path)
        #expect(try await cache.load(retaining: [f.first])[f.first] == record)
    }

    @Test func inheritedDescriptorCannotExtendTheCacheLockBeyondItsOwner() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // dup models the shared open file description between fork and exec.
        // A real second writer must be excluded only during the first lease.
        func holdAndDuplicate() throws -> Int32 {
            let fd = open(f.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            let owner = try LocalExclusiveLock(taking: fd, busy: Limits.busy,
                                               unavailable: Limits.unavailable, log: Limits.log)
            #expect(throws: Problem.self) { _ = try OCRCacheDirectory(home: f.home, create: false) }
            return dup(owner.descriptor)
        }
        let inherited = try holdAndDuplicate()
        try #require(inherited >= .zero)
        defer { close(inherited) }
        let next = try #require(try OCRCacheDirectory(home: f.home, create: false))
        #expect(try next.scan().isEmpty)
    }

    @Test func sharedLockConflictOrDirectoryReplacementStopsPublication() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cache = OCRCache(home: f.home)
        let first = try f.record(f.first)
        try await cache.store(first)
        let folder = try #require(try OCRCacheDirectory(home: f.home, create: false))
        let url = f.url(f.first)
        let before = try Data(contentsOf: url)
        let file = try #require(try folder.file(url.lastPathComponent))
        await #expect(throws: Problem.self) { try await cache.store(first) }
        await #expect(throws: Problem.self) { try await cache.clear() }
        let moved = f.home.appending(path: "原目录")
        try FileManager.default.moveItem(at: f.root, to: moved)
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(throws: Problem.self) {
            try folder.publish(Data("替换".utf8), name: url.lastPathComponent, replacing: file)
        }
        #expect(try f.contents().isEmpty)
        #expect(try Data(contentsOf: moved.appending(path: url.lastPathComponent)) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).count == 1)
    }

    @Test func quotaCountsReplacementsWithoutAllocatingTheWholeBudget() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = try #require(try OCRCacheDirectory(home: f.home, create: true))
        let size = 100
        try folder.publish(Data(count: size), name: f.url(f.first).lastPathComponent, replacing: nil)
        let old = try #require(try folder.file(f.url(f.first).lastPathComponent))
        let full = try folder.inventory(bytes: Limits.maxTotal, count: Limits.maxFiles)
        #expect(throws: Problem.self) { try folder.budget(full, replacing: nil, with: 1) }
        #expect(throws: Problem.self) { try folder.budget(full, replacing: old, with: size + 1) }
        let changed = try folder.budget(full, replacing: old, with: size)
        #expect(changed.bytes == Limits.maxTotal)
        #expect(changed.count == Limits.maxFiles)
        let itemsOnly = try folder.inventory(bytes: size, count: Limits.maxFiles)
        #expect(throws: Problem.self) { try folder.budget(itemsOnly, replacing: nil, with: 1) }
        #expect(throws: Problem.self) { try folder.budget(nil, replacing: nil, with: Limits.maxFile + 1) }
    }
}
