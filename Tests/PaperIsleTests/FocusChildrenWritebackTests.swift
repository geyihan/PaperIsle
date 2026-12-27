import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注页外部子任务写入与回读")
struct FocusChildrenWritebackTests {
    private typealias Fixture = OmniActionFixture
    enum Conflict: CaseIterable, Sendable { case closed, moved, linked }

    private enum Sample {
        // OmniActionFixture.isolated locates its anchor by this identifier.
        static let root = "item", group = "group", leaf = "leaf", created = "newChild", other = "other"
        static let title = "补充索引", note = "仅本机保留的校对笔记"
        static let receipt = ["id": created]
        static let leafReceipt = ["id": leaf]
        static let context = FocusChildrenScope(filter: PlanFilter(), known: true)
        static let revision = OmniActionFixture.revision
        static let due = revision + 86_400_000
        static let once = 1

        static func rows(done: Bool = false, added: Bool = false, conflict: Conflict? = nil,
                         leafAvailability: OmniCatalog.OmniAvailability? = nil) throws -> [String] {
            typealias Object = [String: Any]
            func row(_ id: String, parent: String? = nil, closed: Bool = false) throws -> String {
                let status: TaskLinkStatus = closed ? .completed : .open
                let availability: OmniCatalog.OmniAvailability =
                    (id == leaf ? leafAvailability : nil) ?? (closed ? .completed : .available)
                let state: Object = ["repeating": false, "past": false, "modified": revision]
                let meta: Object = ["flagged": id == leaf, "sequential": false, "availability": availability.rawValue,
                                    "completedByChildren": id == group && conflict == .linked]
                var object: Object = ["id": id, "title": id == created ? title : id, "status": status.rawValue,
                                      "project": NSNull(), "tags": [], "parentID": NSNull(), "displayOnly": false,
                                      "planned": NSNull(), "due": NSNull(), "completed": NSNull(),
                                      "completionState": state, "taskMeta": meta]
                if let parent { object["parentID"] = parent }
                if id == group || id == leaf {
                    object["planned"] = revision
                    object["due"] = due
                }
                if closed { object["completed"] = revision }
                return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            }
            var values = try [row(root), row(other),
                              row(group, parent: conflict == .moved ? other : root, closed: conflict == .closed),
                              row(leaf, parent: group, closed: done)]
            if added { values.append(try row(created, parent: group)) }
            return values
        }
    }
    private typealias S = Sample

    @Test("已有子项的父任务允许继续追加，不复制父项日期、备注或完成状态")
    func appendToGroup() async throws {
        try await Fixture.isolated(S.rows()) { store, sync, root in
            defer { sync.stop() }
            let original = try #require(store.items.first(where: { $0.remoteID == S.group }))
            var group = original
            group.note = S.note
            try store.save(group, replacing: original)
            let remote = try FocusChildrenRemote(group, title: S.title, store: store, root: root, context: S.context)
            let draft = remote.draft
            #expect(draft.version == store.generation)
            #expect(draft.id == nil && draft.before == nil)
            #expect(draft.values.title == S.title && draft.values.parentID == S.group)
            #expect(draft.values.projectID == group.project?.id && draft.values.tagIDs.isEmpty)
            #expect(draft.values.planned == nil && draft.values.due == nil && !draft.values.completed)
            let change = try draft.change()
            #expect(change.note == nil && change.execution != nil)
            #expect(throws: Problem.self) { try FocusChildrenRemote(group, title: nil, store: store, root: root, context: S.context) }
            let writer = OmniTaskWriter { _ in try JSONEncoder().encode(S.receipt) }
            let result = try await OmniWriteback().apply(
                draft, store: store, sync: sync, preferences: { Fixture.enabled }, writer: writer,
                reader: Fixture.reader(S.rows(added: true)), validateReadback: remote.verify, links: { [] })
            guard case .saved(let item) = result else { throw OmniSafety.unknown }
            #expect(item.remoteID == S.created && item.title == S.title)
            #expect(store.catalog?.parents[S.created] == S.group)
            #expect(store.catalog?.parents[S.leaf] == S.group)
            #expect(item.note.isEmpty && store.items.contains(group))
            #expect(!sync.requiresRefresh)
        }
    }

    @Test("完成与重开只切换末级状态，保留精确日期、旗标和本机备注", arguments: [false, true])
    func toggleLeaf(done: Bool) async throws {
        try await Fixture.isolated(S.rows(done: done)) { store, sync, root in
            defer { sync.stop() }
            let original = try #require(store.items.first(where: { $0.remoteID == S.leaf }))
            var local = original
            local.note = S.note
            try store.save(local, replacing: original)
            #expect(throws: Problem.self) { try FocusChildrenRemote(original, title: nil, store: store, root: root, context: S.context) }
            let remote = try FocusChildrenRemote(local, title: nil, store: store, root: root, context: S.context)
            let change = try remote.draft.change()
            var expected = try #require(change.before)
            #expect(expected.completed == done && expected.parentID == S.group)
            #expect(expected.planned == OmniActionFixture.start && expected.flagged == true)
            expected.completed.toggle()
            #expect(change.id == S.leaf && change.after == expected)
            #expect(change.note == nil && change.expectedModified == S.revision)
            let writer = OmniTaskWriter { _ in try JSONEncoder().encode(S.leafReceipt) }
            let result = try await OmniWriteback().apply(
                remote.draft, store: store, sync: sync, preferences: { Fixture.enabled }, writer: writer,
                reader: Fixture.reader(S.rows(done: !done)), validateReadback: remote.verify, links: { [] })
            guard case .saved(let item) = result else { throw OmniSafety.unknown }
            #expect(item.id == local.id && item.status == (done ? .todo : .done))
            #expect(item.note == S.note && item.due == local.due && item.planned == local.planned)
            #expect(!sync.requiresRefresh)
        }
    }

    @Test("完成回读的状态与可用性冲突时保留旧快照，不允许重发")
    func inconsistentCompletion() async throws {
        try await Fixture.isolated(S.rows()) { store, sync, root in
            defer { sync.stop() }
            let leaf = try #require(store.items.first { $0.remoteID == S.leaf })
            let remote = try FocusChildrenRemote(leaf, title: nil, store: store, root: root, context: S.context)
            let reader = Fixture.reader(try S.rows(done: true, leafAvailability: .available))
            let writes = OSAllocatedUnfairLock(initialState: Int.zero)
            let writer = OmniTaskWriter { _ in
                writes.withLock { $0 += S.once }
                return try JSONEncoder().encode(S.leafReceipt)
            }
            let service = OmniWriteback()
            @MainActor func submit() async throws -> OmniWriteback.Outcome {
                try await service.apply(remote.draft, store: store, sync: sync, preferences: { Fixture.enabled },
                                        writer: writer, reader: reader, validateReadback: remote.verify, links: { [] })
            }
            let version = store.generation
            guard case .needsRefresh = try await submit() else { throw OmniSafety.unknown }
            #expect(sync.requiresRefresh && store.generation == version && store.items.contains(leaf))
            await #expect(throws: Problem.self) { try await submit() }
            #expect(writes.withLock { $0 } == S.once)
        }
    }

    @Test("新子项回执正确但父项关闭、移动或开启联动时，拒绝合并并拦截重发", arguments: Conflict.allCases)
    func rejectParentDrift(_ conflict: Conflict) async throws {
        try await Fixture.isolated(S.rows()) { store, sync, root in
            defer { sync.stop() }
            let group = try #require(store.items.first(where: { $0.remoteID == S.group }))
            let remote = try FocusChildrenRemote(group, title: S.title, store: store, root: root, context: S.context)
            let reader = Fixture.reader(try S.rows(added: true, conflict: conflict))
            let reply = try await reader.readSnapshot()
            // The returned leaf alone still matches. Only checking its parent chain detects this change.
            try remote.draft.change().verifyExecution(reply, receipt: S.created)
            #expect(throws: Problem.self) { try remote.verify(reply, receipt: S.created) }
            let generation = store.generation, items = store.items, catalog = store.catalog
            let writes = OSAllocatedUnfairLock(initialState: Int.zero)
            let writer = OmniTaskWriter { _ in
                writes.withLock { $0 += S.once }
                return try JSONEncoder().encode(S.receipt)
            }
            let service = OmniWriteback()
            @MainActor func submit() async throws -> OmniWriteback.Outcome {
                try await service.apply(remote.draft, store: store, sync: sync, preferences: { Fixture.enabled },
                                        writer: writer, reader: reader, validateReadback: remote.verify, links: { [] })
            }
            guard case .needsRefresh = try await submit() else { throw OmniSafety.unknown }
            #expect(sync.requiresRefresh && !service.busy)
            await #expect(throws: Problem.self) { try await submit() }
            #expect(writes.withLock { $0 } == S.once)
            #expect(store.generation == generation && store.items == items && store.catalog == catalog)
            try store.checkRevision(generation)
        }
    }
}
