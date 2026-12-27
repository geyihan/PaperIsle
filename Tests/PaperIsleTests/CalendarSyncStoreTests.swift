import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("Apple 日历项目映射与任务关联的本机存储")
struct CalendarSyncStoreTests {
    private typealias Store = CalendarSyncStore
    private typealias Rule = Store.Rule
    private enum Fixture {
        static let folder = "workspace"
        static let previous = "previous"
        static let other = "other"
        static let privateMode = Desktop.privateFileMode
        static let sharedMode = privateMode | Int(S_IRGRP)
        static let invalidJSON = Data("{}".utf8)
        static let extraByte = Data(" ".utf8)
        static let badDigest = "digest"
        static let project = LibraryFormat.sha(Data("示例项目".utf8))
        static let target = "test-calendar"
        static let event = "test-event"
        static let title = "示例任务"
        static let interval = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 1_800)
    }

    @Test("项目映射、任务来源和关联回执跨启动保留，非法更新不覆盖原授权")
    func bindingsRoundTrip() throws {
        try isolated { store, _ in
            let initial = try store.read()
            var archive = initial.value
            archive.grant = UUID()
            archive.config.enabled = true
            archive.config.origins = [.local, .omniFocus]
            archive.config.mappings = [Fixture.project: Fixture.target]
            let item = PlanItem(title: Fixture.title, planned: Fixture.interval.start)
            let draft = CalendarEventDraft(token: UUID(), calendarID: Fixture.target,
                                           interval: Fixture.interval, title: item.title)
            var link = CalendarSyncLink(item: item, draft: draft)
            try link.adopt(.init(token: draft.token, eventID: Fixture.event, calendarID: draft.calendarID,
                                 interval: draft.interval, titleHash: draft.titleHash))
            archive.links[item.reviewIdentity] = link
            let saved = try store.save(archive, replacing: initial)
            let peer = Store(home: store.home)
            #expect(try peer.read() == saved)
            archive.config.origins.removeAll()
            #expect(throws: Problem.self) { try peer.save(archive, replacing: saved) }
            #expect(try store.read() == saved)
        }
    }

    private func isolated(_ body: (Store, URL) throws -> Void) throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let home = root.appending(path: Fixture.folder, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        try body(Store(home: home), home.appending(path: Rule.file))
    }

    @Test("首次读取无写入，重启后核对原记录，同值保存也不能复用旧快照")
    func restartAndStaleBaseline() throws {
        try isolated { store, file in
            let initial = try store.read()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let saved = try store.save(initial.value, replacing: initial)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == Fixture.privateMode)
            let peer = Store(home: store.home)
            let loaded = try peer.read()
            #expect(loaded == saved)
            let latest = try peer.save(loaded.value, replacing: loaded)
            #expect(latest.value == saved.value && latest != saved)
            for old in [initial, saved] {
                #expect(throws: Problem.self) { try store.check(old) }
                #expect(throws: Problem.self) { try store.save(old.value, replacing: old) }
            }
            try store.check(latest)
            #expect(try store.read() == latest)
        }
    }

    @Test("工作区被替换时即使文件都不存在也不得沿用原授权")
    func directoryReplacement() throws {
        try isolated { store, file in
            let fs = FileManager.default
            let first = try store.read()
            let previous = store.home.deletingLastPathComponent().appending(path: Fixture.previous)
            try fs.moveItem(at: store.home, to: previous)
            try fs.createDirectory(at: store.home, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try store.check(first) }
            #expect(throws: Problem.self) { try store.save(first.value, replacing: first) }
            #expect(!fs.fileExists(atPath: file.path))
        }
    }

    @Test("空文件、损坏、篡改和超限不回退为空配置，不覆盖原文件")
    func damagedOrOversized() throws {
        try isolated { store, file in
            let saved = try store.save(CalendarSyncArchive(), replacing: store.read())
            let original = try Data(contentsOf: file)
            var fields = try #require(JSONSerialization.jsonObject(with: original) as? [String: String])
            fields[Fixture.badDigest] = original.base64EncodedString()
            let corrupt = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
            for data in [Data(), Fixture.invalidJSON, original + Fixture.extraByte, corrupt] {
                try data.write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: Fixture.privateMode], ofItemAtPath: file.path)
                #expect(throws: Problem.self) { try store.read() }
                #expect(throws: Problem.self) { try store.save(saved.value, replacing: saved) }
                #expect(try Data(contentsOf: file) == data)
            }
            let handle = try FileHandle(forWritingTo: file)
            let oversized = UInt64(Rule.maxBytes + Fixture.extraByte.count)
            try handle.truncate(atOffset: oversized)
            try handle.close()
            #expect(throws: Problem.self) { try store.read() }
            #expect(throws: Problem.self) { try store.save(saved.value, replacing: saved) }
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
            #expect(size?.uint64Value == oversized)
        }
    }

    @Test("外部放宽权限、硬链接与符号链接均停止同步")
    func permissionsAndAliases() throws {
        try isolated { store, file in
            let fs = FileManager.default
            let saved = try store.save(CalendarSyncArchive(), replacing: store.read())
            let bytes = try Data(contentsOf: file)
            func rejected() {
                #expect(throws: Problem.self) { try store.read() }
                #expect(throws: Problem.self) { try store.check(saved) }
                #expect(throws: Problem.self) { try store.save(saved.value, replacing: saved) }
            }
            try fs.setAttributes([.posixPermissions: Fixture.sharedMode], ofItemAtPath: file.path)
            rejected()
            try fs.setAttributes([.posixPermissions: Fixture.privateMode], ofItemAtPath: file.path)
            try store.check(saved)
            let other = store.home.appending(path: Fixture.other)
            try fs.linkItem(at: file, to: other)
            rejected()
            try fs.removeItem(at: file)
            try fs.createSymbolicLink(at: file, withDestinationURL: other)
            rejected()
            #expect(try Data(contentsOf: other) == bytes)
        }
    }

    @Test("同步锁拒绝并行创建，锁内允许记录回执，异常退出可重新获取")
    func exclusiveLease() throws {
        try isolated { store, _ in
            let peer = Store(home: store.home)
            let saved = try store.withExclusiveSync {
                let initial = try store.read()
                let result = try store.save(initial.value, replacing: initial)
                do {
                    _ = try peer.withExclusiveSync { Issue.record("并发进程不应进入同步流程") }
                } catch let error as Problem {
                    #expect(error.message == Rule.busy.message)
                }
                return result
            }
            #expect(throws: CancellationError.self) {
                try peer.withExclusiveSync { () -> Void in throw CancellationError() }
            }
            try peer.withExclusiveSync { try peer.check(saved) }
        }
    }

    @Test("锁文件在操作期间被替换时不能确认同步成功")
    func replacedLease() throws {
        try isolated { store, _ in
            let fs = FileManager.default
            try store.withExclusiveSync {}
            let files = try fs.contentsOfDirectory(at: store.home, includingPropertiesForKeys: nil)
            let lock = try #require(files.first)
            #expect(throws: Problem.self) {
                try store.withExclusiveSync {
                    try fs.removeItem(at: lock)
                    try Data().write(to: lock)
                    try fs.setAttributes([.posixPermissions: Fixture.privateMode], ofItemAtPath: lock.path)
                }
            }
        }
    }
}
