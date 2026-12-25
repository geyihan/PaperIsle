import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct LibraryAuditTests {
    private let fs = FileManager.default

    private func fixture(_ work: (Library, URL) throws -> Void) throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let lib = try LibraryStore.create(at: root.appending(path: "资料"), name: "资料")
        let original = root.appending(path: "交付.txt")
        try Data("交付记录".utf8).write(to: original)
        let one = try LibraryStore.save(.init(title: "甲", body: "验收"), in: lib, importing: [original])
        let two = try LibraryStore.save(.init(title: "乙", body: "跟进"), in: one, importing: [original])
        try work(two, original)
    }

    @Test func auditCountsSharedBytesOnceAndLeavesUnreferencedFilesUntouched() throws {
        try fixture { lib, _ in
            let orphan = lib.root.appending(path: "Wiki/笔记.md")
            let arbitrary = Data("独立的 Markdown".utf8)
            try arbitrary.write(to: orphan)
            let expected = try LibraryStore.usage(of: lib)
            let report = try LibraryAudit.inspect(at: lib.root, expectedID: lib.id, revision: lib.revision)
            #expect(report.documents == 2 && report.originals == 1 && report.findings.isEmpty)
            #expect(report.bytesRead == expected.contentBytes)
            #expect(try Data(contentsOf: orphan) == arbitrary)
            #expect(try LibraryStore.load(at: lib.root).revision == lib.revision)
        }
    }

    @Test func corruptBodiesAndMissingAttachmentsReturnOneFindingPerPath() throws {
        try fixture { lib, _ in
            let before = try Data(contentsOf: lib.root.appending(path: Policy.manifest))
            let manifest = try LibraryFormat.Manifest.validated(before)
            let page = try #require(manifest.documents.first)
            let source = try #require(page.sources.first)
            let bad = Data("外部修改".utf8)
            let body = lib.root.appending(path: page.path)
            try bad.write(to: body)
            let missing = lib.root.appending(path: source.path)
            try fs.removeItem(at: missing)
            #expect(throws: Problem.self) { _ = try LibraryStore.load(at: lib.root) }
            let report = try LibraryAudit.inspect(at: lib.root)
            #expect(report.findings.map(\.reason) == [.mismatch, .unreadable])
            #expect(report.findings.map(\.id) == [page.path, source.path])
            #expect(report.findings.last?.documents.count == 2)
            #expect(try Data(contentsOf: body) == bad)
            #expect(!fs.fileExists(atPath: missing.path))
            #expect(try Data(contentsOf: lib.root.appending(path: Policy.manifest)) == before)
        }
    }

    @Test func linksDoNotSubstituteForValidFiles() throws {
        try fixture { lib, original in
            let src = try #require(lib.documents.first?.sources.first)
            let path = lib.root.appending(path: LibraryFormat.Original(src).path)
            try fs.removeItem(at: path)
            try fs.createSymbolicLink(at: path, withDestinationURL: original)
            let report = try LibraryAudit.inspect(at: lib.root)
            #expect(report.findings.map(\.reason) == [.unreadable])
            #expect(try fs.destinationOfSymbolicLink(atPath: path.path) == original.path)
        }
    }

    @Test func rejectsWrongLibraryInvalidManifestAndConcurrentReplacement() throws {
        try fixture { lib, _ in
            #expect(throws: Problem.self) { _ = try LibraryAudit.inspect(at: lib.root, expectedID: UUID()) }
            #expect(throws: Problem.self) { _ = try LibraryAudit.inspect(at: lib.root, revision: UUID()) }
            let url = lib.root.appending(path: Policy.manifest)
            #expect(throws: Problem.self) {
                _ = try LibraryAudit.inspect(at: lib.root) { event in
                    if event.checked == event.total { try? Data("{}".utf8).write(to: url, options: .atomic) }
                }
            }
            #expect(throws: Problem.self) { _ = try LibraryAudit.inspect(at: lib.root) }
            let remaining = try Data(contentsOf: url)
            #expect(remaining == Data("{}".utf8))
        }
    }

    @Test func invalidBodyAndSourceDetectedEvenWithMatchingHashes() throws {
        try fixture { lib, _ in
            let url = lib.root.appending(path: Policy.manifest)
            let data = try Data(contentsOf: url)
            let manifest = try LibraryFormat.Manifest.validated(data)
            let page = try #require(manifest.documents.first)
            let source = try #require(page.sources.first)
            let bad = Data([0x00, 0xff])
            let digest = LibraryFormat.sha(bad)
            try bad.write(to: lib.root.appending(path: page.path))
            try bad.write(to: lib.root.appending(path: source.path.replacingOccurrences(of: source.digest, with: digest)))
            let updated = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: page.digest, with: digest)
                .replacingOccurrences(of: source.digest, with: digest)
            try Data(updated.utf8).write(to: url)
            let report = try LibraryAudit.inspect(at: lib.root)
            #expect(report.findings.map(\.reason) == [.markdown, .original])
        }
    }
}
