import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图项目隐藏与恢复")
struct GanttVisibilityTests {
    private typealias Settings = GanttVisibility
    private enum Sample {
        static let start = "2026-12-14", end = "2026-12-21"
        static let folder = OmniCatalog.Folder(id: "shop", name: "书店", parentID: nil)
        static let project = OmniCatalog.Project(id: "main", name: "筹备", folderID: folder.id)
        static let facet = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let namesake = PlanFacet(id: "another", path: facet.path)
        static let moved = PlanFacet(id: project.id, path: ["活动", "签售"])
        static let tag = PlanFacet(id: "books", path: ["图书"])
        static let done = "校对清单", open = "安排展示", parent = "parent", leaf = "leaf"
        static let absent = "absent", cancelled = "cancelled", inbox = "inbox"
        static let padding = "a", space = " ", invalid = "bad/id", overflow = 1
        static let invalidJSON = [
            " ", "{}", "[]", #"{"hidden":true,"hideCompleted":false}"#,
            #"{"hidden":[],"hideCompleted":1}"#, #"{"hidden":[],"hideCompleted":"true"}"#,
            #"{"hidden":["main","main"],"hideCompleted":true}"#, #"{"hidden":[null],"hideCompleted":false}"#,
            #"{"hidden":[],"hideCompleted":false,"title":"x"}"#, #"{"hidden":[]}"#
        ]
    }
    private typealias S = Sample
    private let day: Date, end: Date

    init() throws {
        day = try WeekPolicy.decode(S.start)
        end = try WeekPolicy.decode(S.end)
    }

    private func projects(_ items: [PlanItem], catalog: OmniCatalog? = nil,
                          filter: PlanFilter? = nil) throws -> [GanttProjection.Project] {
        try GanttProjection.make(items: items, catalog: catalog, preferences: .init(),
                                 filter: filter ?? .init(focus: day),
                                 interval: .init(start: day, end: end), now: day).projects
    }

    private func done(_ project: PlanFacet? = S.facet) -> PlanItem {
        PlanItem(title: S.done, status: .done, planned: day, completed: day, project: project)
    }

    private func payload(_ ids: [String]) throws -> String {
        let object: [String: Any] = ["hidden": ids, "hideCompleted": false]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test("默认不隐藏，编码仅保留有序标识和完成开关")
    func roundTrip() throws {
        #expect(try Settings.decode("") == Settings())
        #expect(try Settings().encoded().isEmpty)
        let ids = [S.project.id, S.namesake.id]
        let expected = Settings(hidden: Set(ids), hideCompleted: true)
        let text = try expected.encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["hidden", "hideCompleted"])
        #expect(object["hidden"] as? [String] == ids.sorted())
        #expect(try Settings.decode(text) == expected)
        #expect(try Settings.decode(Settings(hideCompleted: true).encoded()) == Settings(hideCompleted: true))
    }

    @Test("拒绝损坏配置、非法标识、过量条目和超大文本")
    func limits() throws {
        for text in S.invalidJSON {
            #expect(throws: Problem.self) { try Settings.decode(text) }
        }
        for id in ["", S.invalid, String(repeating: S.padding, count: TaskLinkPolicy.maxID + S.overflow)] {
            #expect(throws: Problem.self) { try Settings(hidden: [id]).encoded() }
            #expect(throws: Problem.self) { try Settings.decode(payload([id])) }
        }
        let ids = (0..<PlanPolicy.maxPreferences).map { offset in
            let suffix = String(offset)
            return String(repeating: S.padding, count: TaskLinkPolicy.maxID - suffix.utf8.count) + suffix
        }
        let maximum = Settings(hidden: Set(ids))
        #expect(try Settings.decode(maximum.encoded()) == maximum)
        #expect(throws: Problem.self) { try Settings(hidden: maximum.hidden.union([S.project.id])).encoded() }
        let tooMany = ids.indices.map(String.init) + [S.project.id]
        #expect(throws: Problem.self) { try Settings.decode(payload(tooMany)) }
        let oversized = try payload([]) + String(repeating: S.space, count: Settings.maxBytes)
        #expect(throws: Problem.self) { try Settings.decode(oversized) }
    }

    @Test("逐项和批量恢复只影响已列出的标识，重复恢复不关闭自动隐藏")
    func manualRestore() throws {
        let listed: Set = [S.project.id, S.namesake.id, S.absent]
        var draft = Settings(hidden: listed, hideCompleted: true)
        try draft.restore([S.absent], from: listed)
        try draft.restore([S.absent, S.project.id], from: listed)
        #expect(draft == Settings(hidden: [S.namesake.id], hideCompleted: true))
        try draft.restore(listed, from: listed)
        #expect(draft == Settings(hideCompleted: true))
        #expect(try projects([done()]).allSatisfy(draft.hides))
    }

    @Test("拒绝空批次、外来标识、非法清单和过期快照，整批不改动")
    func invalidRestore() throws {
        let initial = Settings(hidden: [S.project.id], hideCompleted: true)
        var draft = initial
        let requests: [(Set<String>, Set<String>)] = [
            ([], initial.hidden), ([S.project.id, S.absent], initial.hidden),
            (initial.hidden, initial.hidden.union([S.invalid])), ([S.absent], [S.absent]),
            (initial.hidden, Set((0..<PlanPolicy.maxPreferences).map(String.init)).union(initial.hidden))
        ]
        for (selection, snapshot) in requests {
            #expect(throws: Problem.self) { try draft.restore(selection, from: snapshot) }
            #expect(draft == initial)
        }
    }

    @Test("撤销恢复原始显示设置，包含自动隐藏和旧版手动标识")
    func undoVisibility() throws {
        let previous = try Settings(hidden: [S.project.id, S.absent], hideCompleted: true).encoded()
        let generation = UUID()
        let change = try #require(try Settings.Change(previous: previous, next: .init(), version: generation))
        #expect(change.applied.isEmpty)
        #expect(try change.restore(change.applied, version: generation) == previous)
        let next = Settings(hidden: [S.namesake.id])
        let first = try #require(try Settings.Change(previous: "", next: next, version: generation))
        #expect(try Settings.decode(first.applied) == next)
        #expect(try first.restore(first.applied, version: generation).isEmpty)
    }

    @Test("外部修改或计划刷新后拒绝用旧设置覆盖")
    func staleUndo() throws {
        let generation = UUID()
        let next = Settings(hidden: [S.project.id])
        let change = try #require(try Settings.Change(previous: "", next: next, version: generation))
        let other = try Settings(hidden: [S.namesake.id]).encoded()
        for (value, version) in [(other, generation), (change.applied, UUID())] {
            #expect(!change.isCurrent(value, version: version))
            #expect(throws: Problem.self) { try change.restore(value, version: version) }
        }
    }

    @Test("等价设置不产生撤销记录，拒绝损坏的旧设置和非法新值")
    func validateChange() throws {
        let version = UUID()
        let old = try payload([S.project.id, S.namesake.id])
        let same = Settings(hidden: [S.namesake.id, S.project.id])
        let unchanged = try Settings.Change(previous: old, next: same, version: version)
        #expect(unchanged == nil)
        #expect(throws: Problem.self) { try Settings.Change(previous: S.invalid, next: same, version: version) }
        #expect(throws: Problem.self) {
            try Settings.Change(previous: old, next: .init(hidden: [S.invalid]), version: version)
        }
    }

    @Test("按标识隐藏，同名项目及替代项目不受影响，原项目改名后仍可恢复")
    func projectIdentity() throws {
        var settings = Settings(hidden: [S.project.id])
        let pair = try projects([done(), done(S.namesake)])
        #expect(pair.filter(settings.hides).map(\.id) == [S.project.id])
        settings = try Settings.decode(settings.encoded())
        #expect(try projects([done(S.namesake)]).filter(settings.hides).isEmpty)
        let returned = try #require(projects([done(S.moved)]).first)
        #expect(settings.hides(returned))
        settings.hidden.remove(returned.id)
        #expect(!settings.hides(returned))
    }

    @Test("收件箱和无项目即使全部完成也不可隐藏")
    func unassigned() throws {
        let inbox = PlanItem(title: S.done, origin: .omniFocus, status: .done, completed: day, remoteID: S.inbox)
        let groups = try projects([done(nil), inbox])
        #expect(Set(groups.map(\.id)) == Set(PlanOrigin.allCases.map(GanttProjection.unassignedKey(for:))))
        for group in groups {
            let forced = Settings(hidden: [group.id], hideCompleted: true)
            #expect(!Settings.canHide(group.id))
            #expect(!forced.hides(group))
            #expect(throws: Problem.self) { try forced.encoded() }
            #expect(throws: Problem.self) { try Settings.decode(payload([group.id])) }
        }
    }

    @Test("进度满时未完成的父项仍保留项目，筛选外的父项不干扰判断")
    func parents() throws {
        let parent = PlanItem(title: S.open, origin: .omniFocus, project: S.facet, remoteID: S.parent)
        let child = PlanItem(title: S.done, origin: .omniFocus, status: .done, completed: day, project: S.facet,
                             tags: [S.tag], remoteID: S.leaf)
        let catalog = OmniCatalog(folders: [S.folder], projects: [S.project],
                                  taskIDs: [S.parent, S.leaf], parents: [S.leaf: S.parent])
        let items = [parent, child]
        let all = try #require(projects(items, catalog: catalog).first)
        #expect(all.total == 1 && all.finished == all.total && !all.allCompleted)
        let filtered = PlanFilter(focus: day, selected: [S.tag.id])
        let subset = try #require(projects(items, catalog: catalog, filter: filtered).first)
        #expect(subset.allCompleted && Settings(hideCompleted: true).hides(subset))
    }

    @Test("临时、跨期或重新打开的未完成任务使项目保留，失联和取消项不干扰判断")
    func allPeriodsAndStates() throws {
        let settings = Settings(hideCompleted: true)
        let absent = PlanItem(title: S.open, origin: .omniFocus, project: S.facet, remoteID: S.absent, missing: true)
        let cancelled = PlanItem(title: S.open, origin: .omniFocus, status: .cancelled,
                                 project: S.facet, remoteID: S.cancelled)
        let items = [done(), absent, cancelled]
        let closed = try #require(projects(items).first)
        #expect(closed.allCompleted && settings.hides(closed) && !Settings().hides(closed))
        let later = PlanItem(title: S.open, planned: end, project: S.facet)
        var extra = PlanItem(title: S.open, status: .doing, extra: true, project: S.facet)
        for open in [later, extra] {
            let current = try #require(projects(items + [open]).first)
            #expect(!current.allCompleted && !settings.hides(current))
            if open.extra { #expect(current.finished == current.total) }
            else { #expect(current.rows.map(\.id) == [items[0].id]) }
        }
        extra.status = .done
        extra.completed = day
        #expect(try projects([extra]).first?.allCompleted == true)
        var reopened = items
        reopened[0].status = .todo
        reopened[0].completed = nil
        #expect(try projects(reopened).filter(settings.hides).isEmpty)
    }

    @Test("目录和来源筛选决定参与判断的任务，手动隐藏和完成开关单独生效")
    func sources() throws {
        let remote = PlanItem(title: S.done, origin: .omniFocus, status: .done, completed: day,
                              project: S.facet, remoteID: S.leaf)
        let local = PlanItem(title: S.open, project: S.facet)
        let catalog = OmniCatalog(folders: [S.folder], projects: [S.project], taskIDs: [S.leaf], parents: [:])
        let items = [remote, local]
        var filter = PlanFilter(focus: day, source: .omniFocus)
        #expect(try projects(items, catalog: catalog, filter: filter).first?.allCompleted == true)
        filter = PlanFilter(focus: day, customer: .init(folderID: S.folder.id))
        #expect(try projects(items, catalog: catalog, filter: filter).first?.allCompleted == true)
        filter.customer?.sources = .all
        let combined = try #require(projects(items, catalog: catalog, filter: filter).first)
        #expect(!combined.allCompleted)
        #expect(!Settings(hideCompleted: true).hides(combined))
        #expect(Settings(hidden: [S.project.id]).hides(combined))
    }
}
