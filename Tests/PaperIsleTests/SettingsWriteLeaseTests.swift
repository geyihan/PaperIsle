import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("挂载设置与报告发布互斥")
struct SettingsWriteLeaseTests {
    private typealias Lease = SettingsWriteLease
    private enum Sample {
        static let day = PlanPolicy.calendar.startOfDay(for: .now)
        static let entry = ReportEntry(context: .init(kind: .day, date: day, filter: .init()),
            source: .init(plan: ReportSourceStamp.digest(nil)), content: .daily(.init(date: day, summary: "合成日报")))
        static let publicMode = Desktop.privateFileMode | Int(S_IROTH)
        static let changed = Data("合成并发写入".utf8)
    }
    private enum Rejected: Error { case denied }
    enum Publication: CaseIterable, Sendable { case new, replace, fork }

    private func isolated(_ body: (WorkspaceFiles) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try body(WorkspaceFiles(home: home))
    }

    @Test("首次保存与已有设置都受保护，同目录其他设置和归档锁互不影响")
    func settingsContention() throws {
        try isolated { files in
            let manager = FileManager.default
            let alternate = files.home.appending(path: UUID().uuidString)
            let state = LocalState(examples: false)
            let archive = try LocalArchiveFile<ReportPolicy>(home: files.home)
            try archive.exclusively {
                do {
                    let held = try Lease.acquire(home: files.home)
                    defer { withExtendedLifetime(held) {} }
                    #expect(throws: Problem.self) { try state.save(to: files.settings) }
                    #expect(!manager.fileExists(atPath: files.settings.path))
                    try state.save(to: alternate)
                    #expect(try !LocalState.read(from: alternate).examples)
                }
                try state.save(to: files.settings)
            }
            let baseline = try Data(contentsOf: files.settings)
            do {
                let held = try Lease.acquire(home: files.home)
                defer { withExtendedLifetime(held) {} }
                #expect(throws: Problem.self) { try LocalState().save(to: files.settings) }
                #expect(try Data(contentsOf: files.settings) == baseline)
            }
            try LocalState().save(to: files.settings)
            #expect(try LocalState.read(from: files.settings).examples)
            for url in [files.settings, files.home.appending(path: Lease.lockName)] {
                let info = try manager.attributesOfItem(atPath: url.path)
                #expect((info[.posixPermissions] as? NSNumber)?.intValue == Desktop.privateFileMode)
            }
        }
    }

    @Test("锁或目标存在链接、权限过宽、内容异常或锁被替换时拒绝写入")
    func unsafePaths() throws {
        try isolated { files in
            let manager = FileManager.default
            let lock = files.home.appending(path: Lease.lockName)
            let target = files.home.appending(path: UUID().uuidString)
            try Sample.changed.write(to: target)
            try manager.createSymbolicLink(at: lock, withDestinationURL: target)
            #expect(throws: Problem.self) { try LocalState().save(to: files.settings) }
            try manager.removeItem(at: lock)
            try Sample.changed.write(to: lock)
            #expect(throws: Problem.self) { _ = try Lease.acquire(home: files.home) }
            try manager.removeItem(at: lock)
            let held = try Lease.acquire(home: files.home)
            defer { withExtendedLifetime(held) {} }
            let sibling = files.home.appending(path: UUID().uuidString)
            try manager.linkItem(at: lock, to: sibling)
            #expect(throws: Problem.self) { try Lease.check(held, home: files.home) }
            try manager.removeItem(at: sibling)
            try manager.setAttributes([.posixPermissions: Sample.publicMode], ofItemAtPath: lock.path)
            #expect(throws: Problem.self) { try Lease.check(held, home: files.home) }
            try manager.moveItem(at: lock, to: sibling)
            try manager.createSymbolicLink(at: files.settings, withDestinationURL: target)
            #expect(throws: Problem.self) { try LocalState().save(to: files.settings) }
            #expect(throws: Problem.self) { try Lease.check(held, home: files.home) }
            #expect(try Data(contentsOf: target) == Sample.changed)
            #expect(try manager.destinationOfSymbolicLink(atPath: files.settings.path) == target.path)
        }
    }

    @Test("普通保存不占用设置锁，带授权的保存遇争用保留原报告并允许重试")
    func guardedOnly() throws {
        try isolated { files in
            let archive = ReportArchive(home: files.home), id = UUID()
            var next = Sample.entry
            next.id = UUID()
            let initial: ReportJournal
            do {
                let held = try Lease.acquire(home: files.home)
                defer { withExtendedLifetime(held) {} }
                initial = try archive.save(Sample.entry, id: id, expected: nil, checkpoint: false)
                #expect(throws: Problem.self) {
                    try archive.save(next, id: id, expected: initial.revision, checkpoint: true) {}
                }
                #expect(try archive.read(id).revision == initial.revision)
            }
            let saved = try archive.save(next, id: id, expected: initial.revision, checkpoint: true) {}
            #expect(try archive.read(id).revision == saved.revision)
            #expect(saved.history.first?.id == Sample.entry.id)
        }
    }

    @Test("新建、替换与升级另存均在临时文件完整落盘后持锁复核，拒绝后不留半份报告",
          arguments: Publication.allCases)
    func rejectedAfterStaging(_ kind: Publication) throws {
        try isolated { files in
            let archive = ReportArchive(home: files.home), id = UUID()
            let original = kind == .new ? nil : try archive.save(Sample.entry, id: id, expected: nil, checkpoint: false)
            var next = Sample.entry
            next.id = UUID()
            if kind == .fork {
                let layout: ReportLayout = try #require(ReportLayout.presets.first)
                next.layout = layout
            }
            let manager = FileManager.default
            let lock = Lease.lockName
            func contents() throws -> Set<String> {
                Set(try manager.contentsOfDirectory(atPath: files.home.path)).subtracting([lock])
            }
            let baseline = try contents()
            var preflight = false, staged = false
            func attempt() throws {
                _ = try archive.save(next, id: id, expected: original?.revision, checkpoint: original != nil) {
                    let added = try contents().subtracting(baseline)
                    guard let name = added.first else { preflight = true; return }
                    let bytes = try Data(contentsOf: files.home.appending(path: name))
                    let book = try JSONDecoder().decode(ReportJournal.self, from: bytes)
                    #expect(book.current.id == next.id)
                    #expect((book.id != id) == (kind == .fork))
                    #expect(throws: Problem.self) { try LocalState().save(to: files.settings) }
                    staged = true
                    throw Rejected.denied
                }
            }
            #expect(throws: Rejected.self) { try attempt() }
            #expect(preflight && staged)
            #expect(try contents() == baseline)
            if let original { #expect(try archive.read(id).revision == original.revision) }
            try LocalState().save(to: files.settings)
        }
    }
}
