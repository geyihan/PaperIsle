import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 列表内连续新建")
struct InlineOmniWriteTests {
    private typealias Write = InlineOmniWrite
    private enum S {
        static let project = "reading", other = "music", sameName = "本周"
        static let tag = "weekend", root = "book", anchor = "chapter", outside = "song"
        static let closed = "done", restricted = "limited", inbox = "inbox", inboxChild = "entry"
        static let first = "idea", second = "quote", third = "author", absent = "missing", layer = "layer"
        static let local = "本地备注", title = "任务名称"
        static let planned = Date(timeIntervalSince1970: 1_800_000_034.5)
        static let due = Date(timeIntervalSince1970: 1_800_086_400)
        static let scale: TimeInterval = 1_000
        static let enabled: ExtensionPreferences = {
            var permissions = ExtensionPreferences()
            permissions.set(.omniFocus, enabled: true)
            return permissions
        }()

        typealias Addition = (id: String, parent: String)
        static func snapshot(_ added: [Addition] = []) throws -> Data {
            typealias Row = [String: Any]
            let projects: [Row] = [project, other].map { ["id": $0, "name": sameName, "folderID": NSNull()] }
            let tags: [Row] = [["id": tag, "path": ["周末"]]]
            func task(_ id: String, parent: String? = nil, projectID: String? = project) -> Row {
                var row: Row = ["id": id, "title": id, "planned": NSNull(), "due": NSNull(),
                                "project": NSNull(), "tags": [], "completed": NSNull(), "parentID": NSNull(),
                                "displayOnly": id == restricted, "status": TaskLinkStatus.open.rawValue]
                if let projectID { row["project"] = ["id": projectID, "path": [sameName]] as Row }
                if let parent { row["parentID"] = parent }
                if id == closed { row["status"] = TaskLinkStatus.completed.rawValue }
                if id == anchor { row["due"] = due.timeIntervalSince1970 * scale }
                if id == anchor || added.contains(where: { $0.id == id }) {
                    row["planned"] = planned.timeIntervalSince1970 * scale
                    row["tags"] = tags
                }
                return row
            }
            let rows = [task(root), task(anchor, parent: root), task(outside, projectID: other),
                        task(closed), task(restricted), task(inbox, projectID: nil),
                        task(inboxChild, parent: inbox, projectID: nil)] + added.map { task($0.id, parent: $0.parent) }
            let snapshot: Row = ["folders": [], "folderCount": Int.zero, "projects": projects,
                                 "projectCount": projects.count, "tags": tags, "tagCount": tags.count,
                                 "items": rows, "count": rows.count]
            return try JSONSerialization.data(withJSONObject: snapshot)
        }
    }

    @MainActor
    private struct Session {
        let store: PlanStore
        let sync: OmniRefreshController
        let checkpoint: OmniWriteCheckpoint
        let writes = OmniWriteback()
        let sent = OSAllocatedUnfairLock(initialState: [OmniTaskChange]())
        let reads = OSAllocatedUnfairLock(initialState: Int.zero)
        var requests: [OmniTaskChange] { sent.withLock { $0 } }

        init(home: URL) async throws {
            store = PlanStore(home: home)
            checkpoint = OmniWriteCheckpoint(home: home)
            sync = OmniRefreshController(checkpoint: checkpoint) { _ in throw PlanPolicy.invalid }
            sync.configure(S.enabled, foreground: true, blocked: true)
            let snapshot = try await OmniPlanReader { try S.snapshot() }.readSnapshot()
            try store.mergeSnapshot(snapshot, links: [])
        }

        func item(_ id: String) throws -> PlanItem {
            try #require(store.items.first { $0.remoteID == id })
        }

        func prepare(_ id: String, _ kind: PlanInsertion = .child) throws -> OmniEditDraft {
            try prepare(item(id), kind)
        }

        func prepare(_ anchor: PlanItem, _ kind: PlanInsertion = .child) throws -> OmniEditDraft {
            try Write.prepare(anchor, kind: kind, items: store.items, preferences: store.preferences,
                              catalog: store.catalog, version: store.generation)
        }

        func submit(_ draft: OmniEditDraft, added: [S.Addition] = [],
                    enabled: Bool = true) async throws -> OmniWriteback.Outcome {
            let writer = OmniTaskWriter { [sent] bytes in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .millisecondsSince1970
                let change = try decoder.decode(OmniTaskChange.self, from: bytes)
                sent.withLock { $0.append(change) }
                guard let receipt = added.last else { return Data() }
                return try JSONEncoder().encode(["id": receipt.id])
            }
            let reader = OmniPlanReader { [reads] in
                reads.withLock { $0 += OmniWritePolicy.one }
                return try S.snapshot(added)
            }
            return try await Write.submit(draft, store: store, sync: sync, writes: writes,
                                          preferences: { enabled ? S.enabled : ExtensionPreferences() },
                                          writer: writer, reader: reader)
        }
    }

    private func isolated(_ test: (Session) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let session = try await Session(home: home)
        defer { session.sync.stop() }
        try await test(session)
        #expect(!session.writes.busy)
    }

    @Test("仅继承锚点的外部标签、计划时间和真实项目，保留收件箱层级")
    func prefill() async throws {
        try await isolated { session in
            let original = try session.item(S.anchor)
            var item = original
            item.note = S.local
            item.planned = PlanPolicy.calendar.startOfDay(for: S.due)
            try session.store.save(item, replacing: original, reason: S.local)
            #expect(throws: Problem.self) { try session.prepare(original) }
            #expect(throws: Problem.self) { try session.prepare(PlanItem(title: S.local)) }
            for kind in [PlanInsertion.child, .sibling] {
                let form = try session.prepare(S.anchor, kind)
                let expected = OmniTaskValues(title: "", projectID: S.project,
                    parentID: kind == .child ? S.anchor : S.root, tagIDs: [S.tag],
                    planned: S.planned, due: nil, completed: false)
                #expect(form.values == expected)
                #expect(form.id == nil && form.before == nil)
                let inbox = try session.prepare(S.inboxChild, kind)
                #expect(inbox.values.projectID == nil && inbox.values.planned == nil)
                #expect(inbox.values.parentID == (kind == .child ? S.inboxChild : S.inbox))
            }
            #expect(try session.prepare(S.inbox, .sibling).values.parentID == nil)
            #expect(session.requests.isEmpty)
        }
    }

    @Test("缩进允许空标题，保持已填字段，拒绝同名跨项目、已完成、受保护或失效上级")
    func placement() async throws {
        try await isolated { session in
            let original = try session.prepare(S.anchor)
            var lifted = try Write.moving(original, under: S.root)
            #expect(lifted.values.parentID == S.root && lifted.values.title.isEmpty)
            lifted.values.title = S.title
            lifted.values.due = S.due
            let root = try Write.moving(lifted, under: nil)
            #expect(root.values.parentID == nil)
            #expect(try Write.moving(root, under: S.root).values == lifted.values)
            for invalid in [S.inbox, S.outside, S.closed, S.restricted, S.absent, ""] {
                #expect(throws: Problem.self) { try Write.moving(root, under: invalid) }
            }
            #expect(session.requests.isEmpty)
        }
    }

    @Test("连续下级和同级使用上一次核对的远端标识，回车重发旧草稿无效")
    func sequence() async throws {
        try await isolated { session in
            var added = [S.Addition]()
            for (id, anchor, kind, parent) in [(S.first, S.anchor, PlanInsertion.child, S.anchor),
                                               (S.second, S.first, .child, S.first),
                                               (S.third, S.second, .sibling, S.first)] {
                var form = try session.prepare(anchor, kind)
                form.values.title = " " + id + " "
                added.append((id, parent))
                let outcome = try await session.submit(form, added: added)
                guard case .saved(let saved) = outcome else { throw PlanArchivePolicy.stale }
                #expect(saved.remoteID == id && saved.title == id)
                #expect(session.store.catalog?.parents[id] == parent)
                #expect(try session.checkpoint.pending() == nil)
                await #expect(throws: Problem.self) { try await session.submit(form, added: added) }
            }
            #expect(session.requests.map(\.after.parentID) == added.map { $0.parent })
            #expect(session.requests.allSatisfy { $0.note == nil && $0.id == nil && $0.after.planned == S.planned })
            #expect(session.reads.withLock { $0 } == added.count)
        }
    }

    @Test("原地录入保留同级父项，连续 Tab 和升层只改待写目标")
    func keyboard() async throws {
        try await isolated { session in
            let store = session.store
            let anchor = try session.item(S.anchor)
            let request = PlanCreationRequest(version: store.generation, day: anchor.planned,
                                              insertion: LocalInsertion(anchor: anchor, kind: .sibling))
            var row = try InlineTaskDraft.prepare(request, items: store.items, preferences: store.preferences,
                                                  catalog: store.catalog, enabled: true, pending: false)
            row.title = S.title
            row.due = S.due
            #expect(try row.checkedOmni().values.parentID == S.root)
            try row.move(inward: true)
            #expect(try row.checkedOmni().values.parentID == S.anchor)
            try row.move(inward: false)
            try row.move(inward: false)
            let lifted = try row.checkedOmni()
            #expect(lifted.values.parentID == nil && lifted.values.projectID == S.project)
            #expect(lifted.values.title == S.title && lifted.values.due == S.due)
            #expect(lifted.values.planned == S.planned && lifted.values.tagIDs == [S.tag])
            #expect(session.requests.isEmpty && store.generation == request.version)
        }
    }

    @Test("隔离 Omni 草稿默认保留短横线数字候选，显式填入才修改待写值且不发起写入")
    func hyphenDateDraft() async throws {
        try await isolated { session in
            enum DraftSample {
                static let plain = "01-05"
                static let ambiguous = "06-10 学习"
                static let cleaned = "学习"
            }
            let store = session.store
            let anchor = try session.item(S.anchor)
            let request = PlanCreationRequest(version: store.generation, day: anchor.planned,
                                              insertion: LocalInsertion(anchor: anchor, kind: .sibling))
            var row = try InlineTaskDraft.prepare(request, items: store.items, preferences: store.preferences,
                                                  catalog: store.catalog, enabled: true, pending: false)
            let reference = try WeekPolicy.decode("2026-12-28")
            let expected = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 6, day: 10)))

            row.title = DraftSample.plain
            #expect(row.suggestion(at: reference) == nil)
            let plainDraft = try row.submitting(at: reference).checkedOmni()
            #expect(plainDraft.values.title == DraftSample.plain)
            #expect(plainDraft.values.planned == S.planned)
            #expect(plainDraft.values.parentID == S.root)

            row.title = DraftSample.ambiguous
            let match = try #require(row.suggestion(at: reference))
            #expect(match.requiresConfirmation && !match.ambiguous)
            let unconfirmed = try row.submitting(at: reference).checkedOmni()
            #expect(unconfirmed.values.title == DraftSample.ambiguous)
            #expect(unconfirmed.values.planned == S.planned)
            #expect(unconfirmed.values.parentID == S.root)

            try row.apply(match, now: reference)
            let applied = try row.checkedOmni()
            #expect(applied.values.title == DraftSample.cleaned)
            let appliedDay = try #require(applied.values.planned)
            #expect(PlanPolicy.calendar.isDate(appliedDay, inSameDayAs: expected))
            #expect(applied.values.parentID == S.root)
            #expect(session.requests.isEmpty && store.generation == request.version)
        }
    }

    @Test("缩进到最大层后仍能新建同级，继续缩进被拒绝")
    func depthLimit() async throws {
        try await isolated { session in
            var layers = [S.Addition]()
            for depth in OmniWritePolicy.one..<PlanPolicy.maxDepth {
                layers.append((S.layer + String(depth), layers.last?.id ?? S.root))
            }
            let snapshot = try await OmniPlanReader { [layers] in try S.snapshot(layers) }.readSnapshot()
            try session.store.mergeSnapshot(snapshot, links: [])
            let last = try #require(layers.last)
            let draft = try session.prepare(last.id, .sibling)
            #expect(draft.values.parentID == last.parent)
            #expect(throws: Problem.self) { try session.prepare(last.id) }
            #expect(throws: Problem.self) { try Write.moving(draft, under: last.id) }
            #expect(session.requests.isEmpty)
        }
    }

    @Test("从项目顶层新建不越过同名项目限制，收件箱与项目独立")
    func scopedRoot() async throws {
        try await isolated { session in
            let store = session.store
            let request = PlanCreationRequest(version: store.generation, day: nil,
                                              projectID: S.project, preferOmni: true)
            let draft = try request.resolve(items: store.items, preferences: store.preferences,
                                            catalog: store.catalog, enabled: true)
            var root = try #require(draft.omni)
            #expect(root.values.parentID == nil && root.values.projectID == S.project)
            root.values.title = S.first
            for invalid in [nil, S.other] {
                root.selectProject(invalid)
                await #expect(throws: Problem.self) { try await session.submit(root) }
            }
            #expect(session.requests.isEmpty)
        }
    }

    @Test("行内创建不会编辑已有任务，权限、标题、工作范围和计划版本变化会在提交前中止")
    func invalid() async throws {
        try await isolated { session in
            var edit = try OmniEditDraft(target: .edit(session.item(S.anchor)), catalog: session.store.catalog,
                                         items: session.store.items, version: session.store.generation)
            edit.values.title = S.title
            await #expect(throws: Problem.self) { try await session.submit(edit) }
            var draft = try session.prepare(S.anchor)
            for title in [" ", S.title + "\n", String(repeating: "x", count: PlanPolicy.maxTitle + OmniWritePolicy.one)] {
                draft.values.title = title
                await #expect(throws: Problem.self) { try await session.submit(draft) }
            }
            draft.values.title = S.first
            await #expect(throws: Problem.self) { try await session.submit(draft, enabled: false) }
            var preferences = session.store.preferences
            preferences.workScope.excludedProjects.insert(S.project)
            try session.store.configure(preferences)
            await #expect(throws: Problem.self) { try await session.submit(draft) }
            #expect(throws: Problem.self) { try session.prepare(S.anchor) }
            #expect(session.requests.isEmpty)
            #expect(try session.checkpoint.pending() == nil)
        }
    }

    @Test("提交结果未知或读回层级错误时保留检查点，拒绝生成错误的下一项或二次写入")
    func uncertain() async throws {
        for added: [S.Addition] in [[], [(S.first, S.root)]] {
            try await isolated { session in
                var draft = try session.prepare(S.anchor)
                draft.values.title = S.first
                let outcome = try await session.submit(draft, added: added)
                guard case .needsRefresh = outcome else { throw PlanArchivePolicy.stale }
                #expect(session.sync.requiresRefresh)
                #expect(try session.checkpoint.pending() != nil)
                var next = try session.prepare(S.anchor)
                next.values.title = S.second
                await #expect(throws: Problem.self) { try await session.submit(next) }
                #expect(session.requests.count == OmniWritePolicy.one)
                #expect(session.reads.withLock { $0 } == added.count)
            }
        }
    }
}
