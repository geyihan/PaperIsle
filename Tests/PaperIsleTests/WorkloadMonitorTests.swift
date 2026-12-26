import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("空计划与首次保存监听")
struct WorkloadMonitorTests {
    private typealias Archive = LocalArchiveFile<PlanArchivePolicy>
    private enum Sample {
        static let task = "首条计划", sibling = "sibling", target = "target", remote = "remote"
        static let settle = Duration.milliseconds(50)
        static let timeout = Duration.seconds(5)
    }

    private func isolated(_ body: (URL) async throws -> Void) async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        try await body(root)
    }

    private func expectInvalidation(_ watch: Task<Void, Error>, expected: Problem? = nil,
                                    change: () async throws -> Void) async throws {
        defer { watch.cancel() }
        try await Task.sleep(for: Sample.settle)
        try await change()
        // Start the timeout after change() so it only measures post-write invalidation response.
        let deadline = Task {
            try await Task.sleep(for: Sample.timeout)
            watch.cancel()
        }
        defer { deadline.cancel() }
        do {
            try await watch.value
            Issue.record("存档变化后未使旧快照失效。")
        } catch let error as Problem {
            if let expected { #expect(error.message == expected.message) }
        }
    }

    @Test("空计划允许打开，其他文件的创建和删除不使分析失效，取消后不留下计划文件")
    func emptySnapshotAndCancellation() async throws {
        try await isolated { root in
            let store = PlanStore(home: root)
            let input = try WorkloadInput(store: store, filter: .init(), omniEnabled: false)
            #expect(try input.scope().rows.isEmpty)
            let watch = Task { try await store.monitorRevision(input.version) }
            defer { watch.cancel() }
            try await Task.sleep(for: Sample.settle)
            let sibling = root.appending(path: Sample.sibling)
            try Data(Sample.task.utf8).write(to: sibling)
            try await Task.sleep(for: Sample.settle)
            try FileManager.default.removeItem(at: sibling)
            try await Task.sleep(for: Sample.settle)
            watch.cancel()
            try await watch.value
            try store.checkRevision(input.version)
            #expect(try Archive(home: root).read() == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @Test("无关目录事件后仍可捕获其他进程首次保存，原快照不自动载入")
    func firstSave() async throws {
        try await isolated { root in
            let store = PlanStore(home: root), external = PlanStore(home: root)
            let version = store.generation
            let watch = Task { try await store.monitorRevision(version) }
            try await expectInvalidation(watch, expected: PlanArchivePolicy.stale) {
                try Data(Sample.task.utf8).write(to: root.appending(path: Sample.sibling))
                try await Task.sleep(for: Sample.settle)
                try store.checkRevision(version)
                try external.save(PlanItem(title: Sample.task), replacing: nil)
            }
            #expect(store.generation == version && store.items.isEmpty)
            #expect(throws: Problem.self) { try store.checkRevision(version) }
            store.reload()
            #expect(store.generation != version && store.items == external.items)
        }
    }

    @Test("已有计划被移除后失效，不降级为空目录监听")
    func deletedArchive() async throws {
        try await isolated { root in
            let store = PlanStore(home: root)
            try store.save(PlanItem(title: Sample.task), replacing: nil)
            let version = store.generation
            let watch = Task { try await store.monitorRevision(version) }
            try await expectInvalidation(watch) {
                try FileManager.default.removeItem(at: root.appending(path: PlanArchivePolicy.file))
            }
            #expect(store.generation == version && store.items.map(\.title) == [Sample.task])
            #expect(throws: Problem.self) { try Archive(home: root).observeChanges({}).cancel() }
        }
    }

    @Test("任务关联初始为空时只响应外部首次关联，计划保存不会替代关联变更")
    func firstExternalLink() async throws {
        try await isolated { root in
            let store = PlanStore(home: root), external = TaskLinkStore(home: root)
            let links = store.taskLinks
            let key = EntryKey(library: UUID(), document: UUID())
            let watch = Task { try await links.monitorRevision() }
            try await expectInvalidation(watch, expected: TaskLinkArchivePolicy.stale) {
                try store.save(PlanItem(title: Sample.task), replacing: nil)
                try await Task.sleep(for: Sample.settle)
                try links.checkRevision()
                try external.reserve(id: UUID(), key: key, anchor: nil, title: Sample.task)
            }
            #expect(links.items.isEmpty && external.items.count == 1)
            #expect(throws: Problem.self) { try links.checkRevision() }
            try store.checkRevision(store.generation)
        }
    }

    @Test("同一任务关联对象保存后，新基准可读但此前启动的监听必须失效")
    func localLinkCommit() async throws {
        try await isolated { root in
            let links = TaskLinkStore(home: root), id = UUID()
            let key = EntryKey(library: UUID(), document: UUID())
            try links.reserve(id: id, key: key, anchor: nil, title: Sample.task)
            let watch = Task { try await links.monitorRevision() }
            try await expectInvalidation(watch, expected: TaskLinkArchivePolicy.stale) {
                try links.bind(id: id, remoteID: Sample.remote)
                try links.checkRevision()
            }
            #expect(links.items.first?.remoteID == Sample.remote)
            try links.checkRevision()
        }
    }

    @Test("仅允许真实缺失的文件回退到已校验目录，拒绝空文件、符号链接和被替换的父目录")
    func unsafeEntriesAndDirectoryReplacement() async throws {
        try await isolated { root in
            let fs = FileManager.default
            let home = root.appending(path: Sample.sibling, directoryHint: .isDirectory)
            try fs.createDirectory(at: home, withIntermediateDirectories: false)
            let archive = try Archive(home: home)
            let path = home.appending(path: PlanArchivePolicy.file)
            let target = root.appending(path: Sample.target)
            try Data().write(to: path)
            #expect(throws: Problem.self) { try archive.observeChanges(allowMissing: true, {}).cancel() }
            try fs.removeItem(at: path)
            try Data(Sample.task.utf8).write(to: target)
            try fs.createSymbolicLink(at: path, withDestinationURL: target)
            #expect(throws: Problem.self) { try archive.observeChanges(allowMissing: true, {}).cancel() }
            try fs.removeItem(at: path)
            try fs.removeItem(at: home)
            try fs.createDirectory(at: home, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try archive.observeChanges(allowMissing: true, {}).cancel() }
            #expect(try Data(contentsOf: target) == Data(Sample.task.utf8))
        }
    }
}
