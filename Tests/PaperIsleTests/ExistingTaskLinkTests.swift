import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("已同步任务与知识库文档的本机关联")
struct ExistingTaskLinkTests {
    private enum Sample {
        static let id = "source", other = "other", past = "source.1"
        static let project = "reading", moved = "archive", projectName = "阅读计划"
        static let title = "整理阅读卡片", renamed = "完成整理"
        static let library = "练习资料", document = "阅读笔记"
        static let quote = "只在原文中定位这段摘录", privateNote = "未选内容只留在文档"
        static let delay: TimeInterval = 60
        static let observed = Date().addingTimeInterval(-delay)
        static let next = observed.addingTimeInterval(delay / 2)
        static let later = observed.addingTimeInterval(delay * 2)
    }

    private func entry(_ document: Document? = nil) -> Entry {
        let doc = document ?? Document(title: Sample.document, body: Sample.quote + "\n\n" + Sample.privateNote)
        let lib = Library(id: UUID(), name: Sample.library, revision: UUID(),
                          root: URL.temporaryDirectory.appending(path: Sample.library), documents: [doc])
        return Entry(library: lib, mode: .readOnly, doc: doc)
    }

    private func clipping(_ source: Entry) throws -> Clipping {
        let page = ReadingPage(entry: source, sourceID: nil)
        let range = (page.text as NSString).range(of: Sample.quote)
        return try ClippingAnchor.capture(entry: source, page: page, selection: range)
    }

    private func snapshot(title: String = Sample.title, project: String = Sample.project,
                          ids: [String] = [Sample.id], status: TaskLinkStatus = .open,
                          history: Set<String> = [], parents: [String: String] = [:]) -> OmniSnapshot {
        let records = ids.map { id in
            OmniPlanRecord(id: id, title: title, project: .init(id: project, path: [Sample.projectName]), tags: [],
                           planned: Sample.observed, due: nil, completed: history.contains(id) ? Sample.observed : nil,
                           status: history.contains(id) ? .completed : status)
        }
        let states = ids.map { id in
            (id, OmniCatalog.CompletionState(repeating: !history.isEmpty, past: history.contains(id), modified: nil))
        }
        return OmniSnapshot(items: records, catalog: .init(
            folders: [], projects: [.init(id: project, name: Sample.projectName, folderID: nil)],
            taskIDs: ids, parents: parents, tags: [], plannedDates: Dictionary(uniqueKeysWithValues: ids.map {
                ($0, Sample.observed)
            }), displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
    }

    private func isolated(_ sample: OmniSnapshot? = nil, run: (PlanStore, URL, PlanItem, Entry) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let plans = PlanStore(home: home)
        try plans.mergeSnapshot(sample ?? snapshot(), links: [], at: Sample.observed)
        let task = try #require(plans.items.first)
        try run(plans, home, task, entry())
    }

    @Test("补充摘录跨库反查，保留回执，刷新和单独解除都不改变原始来源")
    func additionalReferences() throws {
        try isolated { plans, home, task, primary in
            let other = entry()
            let bound = try plans.attachDocument(task, to: primary, version: plans.generation)
            let receipts = plans.taskLinks.items
            let quote = try clipping(other)
            let link = TaskMaterial(key: other.id, anchor: quote)
            let mismatched = TaskMaterial(key: primary.id, anchor: quote)
            #expect(throws: Problem.self) { try mismatched.validate() }
            let item = try plans.setMaterial(link, on: bound, linked: true, version: plans.generation)
            #expect(item.documentKeys == [primary.id, other.id])
            #expect(plans.materialIndex.tasks(for: other.id) == [task.id])
            try plans.mergeSnapshot(snapshot(title: Sample.renamed), links: plans.taskLinks.items, at: Sample.next)
            let live = try #require(plans.items.first)
            #expect(live.title == Sample.renamed && live.materials == [link])
            #expect(PlanStore(home: home).items == [live])
            let reduced = try plans.setMaterial(link, on: live, linked: false, version: plans.generation)
            #expect(reduced.key == primary.id && reduced.materials == nil)
            #expect(plans.taskLinks.items == receipts)
            #expect(plans.materialIndex.tasks(for: primary.id) == [task.id])
        }
    }

    @Test("编辑器选区只在已保存正文准确对应时建立，空选区关联整篇")
    func writingSelection() throws {
        let doc = entry()
        let body = doc.doc.body
        let range = (body as NSString).range(of: Sample.quote)
        let clip = try DocumentTaskUI.selection(in: body, range: range, entry: doc)
        #expect(clip?.quote == Sample.quote && clip?.key == doc.id)
        #expect(try DocumentTaskUI.selection(in: body, range: NSRange(), entry: doc) == nil)
        #expect(throws: Problem.self) { try DocumentTaskUI.selection(in: body + "未保存", range: range, entry: doc) }
        #expect(throws: Problem.self) { try DocumentTaskUI.selection(in: body, range: NSRange(location: NSNotFound, length: 1), entry: doc) }
    }

    @Test("只提交一次关联，立即更新筛选和项目，离线重启与解绑不改任务或项目手动关联")
    func singleCommitAndRemoval() throws {
        try isolated { plans, home, item, source in
            let file = home.appending(path: PlanArchivePolicy.file)
            let before = try Data(contentsOf: file), token = plans.generation
            let attached = try plans.attachDocument(item, to: source, version: token)
            #expect(plans.generation != token && plans.lastSync == Sample.observed)
            #expect(plans.items == [attached] && attached.key == source.id)
            #expect(try Data(contentsOf: file) == before)
            #expect(plans.taskLinks.items.count == 1 && plans.taskLinks.items.first?.remoteID == item.remoteID)
            #expect(plans.displayTaskLinks(for: source.id).first?.checked == Sample.observed)
            let filter = PlanFilter(scope: .day, focus: Sample.observed, selected: [source.id.library.uuidString])
            let prefs = PlanPreferences(group: .library)
            let page = try PlanProjection.make(items: plans.items, preferences: prefs, filter: filter)
            #expect(page.rows == [attached])
            let restored = PlanStore(home: home)
            #expect(restored.items == [attached])
            let catalog = try #require(restored.catalog)
            let shelf = Shelf(library: source.library, mode: source.mode)
            let rows = try OmniProjectDocumentPage(projectIDs: [Sample.project], editable: Sample.project,
                catalog: catalog, documents: restored.projectDocuments, items: restored.items,
                shelves: [shelf], indexes: [shelf.id: LibraryIndex(source.library)], query: "").rows
            #expect(rows.map(\.id) == [source.id] && rows.first?.source.tasks == 1)
            try restored.setProjectDocument(source.id, projectID: Sample.project, linked: true, version: restored.generation)
            let detached = try restored.detachDocument(attached, version: restored.generation)
            #expect(detached == item && restored.items == [item])
            #expect(restored.projectDocuments[Sample.project] == [source.id])
            #expect(try PlanProjection.make(items: restored.items, preferences: prefs, filter: filter).rows.isEmpty)
            #expect(PlanStore(home: home).items == [item])
            #expect(restored.taskLinks.items.isEmpty)
        }
    }

    @Test("周复盘重载用同一份关联比较排期，保留草稿并读取另一窗口的解绑")
    func weeklyReload() throws {
        try isolated { plans, home, item, source in
            let attached = try plans.attachDocument(item, to: source, version: plans.generation)
            let start = PlanFilter(scope: .week, focus: Sample.observed).interval.start
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let draft = WeekScheduleDraft(changes: [item.id: next], reason: Sample.renamed)
            _ = try plans.reloadWeek(start: start, notes: .init(), draft: draft, version: plans.generation)
            #expect(plans.items == [attached])
            let other = PlanStore(home: home)
            _ = try other.detachDocument(attached, version: other.generation)
            _ = try plans.reloadWeek(start: start, notes: .init(), draft: draft, version: plans.generation)
            #expect(plans.items == [item] && plans.taskLinks.items.isEmpty)
        }
    }

    @Test("同名文档不能接管选区，文本不进入计划归档或报告，移除后重载不恢复旧引用")
    func anchorAndPrivacy() throws {
        try isolated { plans, home, item, source in
            let anchor = try clipping(source)
            let other = entry(source.doc)
            #expect(throws: Problem.self) {
                try plans.attachDocument(item, to: other, anchor: anchor, version: plans.generation)
            }
            let linked = try plans.attachDocument(item, to: source, anchor: anchor, version: plans.generation)
            #expect(linked.anchor == anchor && plans.displayTaskLinks(for: other.id).isEmpty)
            #expect(throws: Problem.self) {
                try ClippingTarget(anchor, in: [Shelf(library: other.library, mode: other.mode)])
            }
            let target = try ClippingTarget(anchor, in: [Shelf(library: source.library, mode: source.mode)])
            #expect(target.range.length == Sample.quote.utf16.count)
            try plans.configure(PlanPreferences(group: .library))
            let cached = try Data(contentsOf: home.appending(path: PlanArchivePolicy.file))
            let links = try Data(contentsOf: home.appending(path: TaskLinkArchivePolicy.file))
            #expect(!String(decoding: cached, as: UTF8.self).contains(Sample.quote))
            #expect(!String(decoding: links, as: UTF8.self).contains(Sample.privateNote))
            let filter = PlanFilter(scope: .day, focus: Sample.observed)
            let page = try PlanProjection.make(items: plans.items, preferences: plans.preferences, filter: filter)
            let report = try PlanReport.make(page: page, filter: filter, group: .library)
            #expect(!report.markdown.contains(Sample.quote))
            let reopened = PlanStore(home: home)
            #expect(reopened.items.first?.anchor == anchor)
            let visible = try #require(reopened.displayTaskLinks(for: source.id).first)
            #expect(try reopened.linkedTask(for: visible) == linked)
            try reopened.removeDocumentLink(visible)
            #expect(throws: Problem.self) { try reopened.linkedTask(for: visible) }
            #expect(throws: Problem.self) { try plans.taskLinks.checkRevision() }
            plans.reload()
            #expect(plans.items == [item] && plans.taskLinks.items.isEmpty)
            #expect(PlanStore(home: home).items == [item])
        }
    }

    @Test("长标题仅在旧格式显示副本中缩短，重命名和跨项目移动按标识保留关联")
    func statusAndTitle() throws {
        let title = String(repeating: "读", count: PlanPolicy.maxTitle)
        try isolated(snapshot(title: title)) { plans, home, item, source in
            _ = try plans.attachDocument(item, to: source, version: plans.generation)
            let restored = PlanStore(home: home)
            let local = try #require(restored.taskLinks.items.first)
            #expect(local.title.count <= TaskLinkPolicy.maxTitle && local.title != title)
            #expect(restored.displayTaskLinks(for: source.id).first?.title == title)
            try restored.mergeSnapshot(snapshot(title: Sample.renamed, project: Sample.moved, status: .completed),
                                       links: restored.taskLinks.items, at: Sample.next)
            let row = try #require(restored.displayTaskLinks(for: source.id).first)
            #expect(row.title == Sample.renamed && row.status == .completed && row.checked == Sample.next)
            #expect(restored.items.first?.project?.id == Sample.moved && restored.items.first?.key == source.id)
            try restored.taskLinks.refresh(key: source.id, statuses: [Sample.id: .open])
            #expect(restored.displayTaskLinks(for: source.id).first?.status == .open)
            try restored.mergeSnapshot(snapshot(ids: []), links: restored.taskLinks.items, at: Sample.later)
            #expect(restored.displayTaskLinks(for: source.id).first?.status == .missing)
            try restored.mergeSnapshot(snapshot(status: .dropped), links: restored.taskLinks.items, at: Sample.later)
            #expect(restored.displayTaskLinks(for: source.id).first?.status == .dropped)
            try restored.mergeSnapshot(snapshot(), links: restored.taskLinks.items, at: Sample.later)
            #expect(restored.items.first?.key == source.id)
            try restored.clearRemote()
            #expect(restored.items.isEmpty && restored.taskLinks.items == PlanStore(home: home).taskLinks.items)
            #expect(restored.displayTaskLinks(for: source.id).first?.remoteID == Sample.id)
        }
    }

    @Test("历史实例及其下级不可新绑，重复源保持关联，不按同名或标识前缀继承")
    func history() throws {
        let ids = [Sample.id, Sample.past, Sample.other]
        let records = snapshot(ids: ids, history: [Sample.past], parents: [Sample.other: Sample.past])
        try isolated(records) { plans, home, item, source in
            for row in plans.items.dropFirst() {
                #expect(throws: Problem.self) { try plans.attachDocument(row, to: source, version: plans.generation) }
            }
            let linked = try plans.attachDocument(item, to: source, version: plans.generation)
            try plans.mergeSnapshot(records, links: plans.taskLinks.items, at: Sample.next)
            let reopened = PlanStore(home: home)
            #expect(reopened.items.filter { $0.key != nil } == [linked])
        }
    }

    @Test("同一文档可关联多项任务，禁止覆盖已绑定来源和待核对记录")
    func uniquenessAndPending() throws {
        try isolated(snapshot(ids: [Sample.id, Sample.other])) { plans, _, item, source in
            let pending = UUID()
            try plans.taskLinks.reserve(id: pending, key: source.id, anchor: nil, title: Sample.title)
            #expect(throws: Problem.self) { try plans.attachDocument(item, to: source, version: plans.generation) }
            let reservation = try #require(plans.taskLinks.items.first)
            try plans.removeDocumentLink(reservation)
            let linked = try plans.attachDocument(item, to: source, version: plans.generation)
            let alternate = entry(source.doc)
            #expect(throws: Problem.self) {
                try plans.attachDocument(linked, to: alternate, version: plans.generation)
            }
            let second = try #require(plans.items.last)
            _ = try plans.attachDocument(second, to: source, version: plans.generation)
            #expect(Set(plans.displayTaskLinks(for: source.id).compactMap(\.remoteID)) == [Sample.id, Sample.other])
            #expect(plans.displayTaskLinks(for: alternate.id).isEmpty)
        }
    }

    @Test("跨进程并发变更拒绝旧表单，同一计划文件下的关联变更可重新载入")
    func concurrentWriters() throws {
        try isolated { plans, home, item, source in
            let other = PlanStore(home: home), old = plans.generation
            let linked = try other.attachDocument(item, to: source, version: other.generation)
            #expect(throws: Problem.self) { try plans.attachDocument(item, to: entry(), version: old) }
            #expect(plans.items == [item] && plans.taskLinks.items.isEmpty)
            plans.reload()
            #expect(plans.items == [linked] && plans.generation != old)
            #expect(throws: Problem.self) { try plans.detachDocument(linked, version: old) }
            try other.configure(PlanPreferences(group: .library))
            #expect(throws: Problem.self) { try plans.detachDocument(linked, version: plans.generation) }
            #expect(PlanStore(home: home).items == [linked])
            plans.reload()
            _ = try plans.detachDocument(linked, version: plans.generation)
            #expect(throws: Problem.self) { try other.detachDocument(linked, version: other.generation) }
            #expect(PlanStore(home: home).items == [item])
        }
    }

    @Test("损坏关联文件保留原样，不影响本地计划和文档记录，恢复后可重新载入")
    func failClosed() throws {
        try isolated { plans, home, item, source in
            let linked = try plans.attachDocument(item, to: source, version: plans.generation)
            let draft = try PlanWorkflow.document(source)
            try plans.save(draft, replacing: nil)
            let local = try #require(plans.items.first { $0.id == draft.id })
            #expect(local.key == source.id && local.original == draft.planned)
            let file = home.appending(path: TaskLinkArchivePolicy.file)
            let good = try Data(contentsOf: file), bad = Data("{}".utf8)
            try bad.write(to: file)
            plans.reload()
            #expect(plans.taskLinks.issue != nil && plans.items == [local, item])
            #expect(throws: Problem.self) { try plans.attachDocument(item, to: source, version: plans.generation) }
            #expect(try Data(contentsOf: file) == bad)
            try good.write(to: file)
            plans.reload()
            #expect(plans.items == [local, linked])
        }
    }

    @Test("旧计划保留的过期来源不能复活，下次正常保存清除重复数据")
    func oldCacheCannotResurrectLink() throws {
        try isolated { plans, home, item, source in
            let anchor = try clipping(source)
            let linked = try plans.attachDocument(item, to: source, anchor: anchor, version: plans.generation)
            let file = home.appending(path: PlanArchivePolicy.file)
            let data = try Data(contentsOf: file)
            var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            legacy["items"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([linked]))
            let stale = try JSONSerialization.data(withJSONObject: legacy)
            try stale.write(to: file)
            let restored = PlanStore(home: home)
            #expect(restored.items == [linked])
            _ = try restored.detachDocument(linked, version: restored.generation)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [item] && reopened.items.first?.anchor == nil)
            #expect(try Data(contentsOf: file) == stale)
            try reopened.configure(PlanPreferences(group: .tag))
            let updated = try Data(contentsOf: file)
            #expect(!String(decoding: updated, as: UTF8.self).contains(Sample.quote))
        }
    }

    @Test("单篇文档的上限、无效时间、无效来源及过期核对均不会留下占位记录")
    func limitsAndStalePending() throws {
        try isolated { plans, home, item, source in
            let store = plans.taskLinks
            let pending = UUID()
            try store.reserve(id: pending, key: source.id, anchor: nil, title: Sample.renamed)
            let stale = try #require(store.items.first)
            try store.bind(id: pending, remoteID: Sample.other)
            #expect(throws: Problem.self) { try plans.removeDocumentLink(stale) }
            let now = Date()
            let invalid = TaskLink(id: UUID(), key: source.id, anchor: nil, title: Sample.title, created: now,
                                   remoteID: Sample.id, status: .open, checked: now, snapshotAt: Sample.later)
            #expect(throws: Problem.self) { try store.attach(invalid) {} }
            for number in 1..<TaskLinkPolicy.maxPerDocument {
                try store.reserve(id: UUID(), key: source.id, anchor: nil, title: Sample.title + String(number))
            }
            let before = store.items
            #expect(throws: Problem.self) { try plans.attachDocument(item, to: source, version: plans.generation) }
            #expect(store.items == before && TaskLinkStore(home: home).items == before)
            #expect(plans.items == [item])
        }
    }
}
