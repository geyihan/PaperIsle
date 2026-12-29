import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 今日任务")
struct OmniTodayIndexTests {
    private typealias Index = OmniTodayIndex

    private enum Sample {
        static let second: TimeInterval = 1, hour: TimeInterval = 3_600
        static let day = PlanFilter(scope: .day, focus: Date(timeIntervalSinceReferenceDate: 800_000_000)).interval
        static let today = day.start, tomorrow = day.end, now = today.addingTimeInterval(hour)
        static let yesterday = today.addingTimeInterval(-second), soon = now.addingTimeInterval(hour)
        static let last = tomorrow.addingTimeInterval(-second)
        static let folder = OmniCatalog.Folder(id: "customer", name: "东区客户", parentID: nil)
        static let first = OmniCatalog.Project(id: "first", name: "项目2", folderID: folder.id)
        static let same = OmniCatalog.Project(id: "same", name: first.name, folderID: folder.id)
        static let empty = OmniCatalog.Project(id: "empty", name: "项目11", folderID: folder.id)
        static let project = PlanFacet(id: first.id, path: [folder.name, first.name])
        static let twin = PlanFacet(id: same.id, path: project.path)
        static let category = PlanFacet(id: "work", path: ["工作"])
        static let tag = PlanFacet(id: "remote", path: category.path + ["远程"])
        static let another = PlanFacet(id: "other", path: category.path + ["其他"])
        static let source = "cycle", occurrence = "cycle.1", absent = "gone", inboxDone = "inboxDone"
        static let privateNote = "本机备注"
        static let parent = "复核", stage = "校对", firstChild = "标题", secondChild = "脚注"
        static let otherChild = "目录", finishedChild = "封面"

        static func task(_ id: String, status: PlanStatus = .todo, planned: Date? = nil, due: Date? = nil,
                         completed: Date? = nil, project: PlanFacet? = nil, tags: [PlanFacet] = [],
                         remote: Date? = nil, missing: Bool = false) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: planned, completed: completed,
                     due: due, project: project, tags: tags, remoteID: id, missing: missing, remotePlan: remote)
        }

        static func catalog(_ tasks: [PlanItem], parents: [String: String] = [:],
                            times: [String: Date]? = [:]) -> OmniCatalog {
            let live = tasks.filter { $0.origin == .omniFocus && !$0.missing }
            return OmniCatalog(folders: [folder], projects: [empty, same, first], taskIDs: live.compactMap(\.remoteID),
                               parents: parents, tags: times == nil ? nil : [tag, category, another],
                               plannedDates: times, displayOnly: times == nil ? nil : [])
        }

        static func index(_ tasks: [PlanItem], parents: [String: String] = [:],
                          times: [String: Date]? = [:]) throws -> Index {
            try Index(catalog: catalog(tasks, parents: parents, times: times), items: tasks.reversed())
        }
    }

    private typealias S = Sample

    private func outline(_ page: Index.Page, in group: Index.Group) throws -> [TaskBoardOutline.Row] {
        try page.hierarchy.outline(for: page.rows(in: group).map(\.item)).rows
    }

    @Test("个人与客户今日任务按标识聚合同名上级，跨组标题不影响列表、计数和定位")
    func localHierarchyInPersonalAndCustomerSections() throws {
        let parent = PlanItem(title: S.parent, planned: S.today, project: S.project)
        let twin = PlanItem(title: S.parent, project: S.twin)
        let stage = PlanItem(title: S.stage, project: S.project, localParentID: parent.id)
        let first = PlanItem(title: S.firstChild, planned: S.today, project: S.project, tags: [S.tag],
                             localParentID: stage.id)
        let other = PlanItem(title: S.otherChild, planned: S.today, project: S.twin, localParentID: twin.id)
        let second = PlanItem(title: S.secondChild, planned: S.today, project: S.project, localParentID: stage.id)
        let finished = PlanItem(title: S.finishedChild, status: .done, completed: S.now, project: S.project,
                                localParentID: stage.id)
        let planned = [first, other, second, parent]
        let items = planned + [stage, twin, finished]
        let customer = try Index(catalog: S.catalog(items), items: items)
        let personal = try Index.Personal(items: items, catalog: nil, enabled: false, preferences: .init(), origin: .local)
        let branch = Index.Filter(folderID: S.folder.id, sources: .all)
        for page in try [personal.page(now: S.now), customer.page(now: S.now, filter: branch)] {
            #expect(page.rows(in: .planned).map(\.item) == planned)
            let rows = try outline(page, in: .planned)
            #expect(rows.map(\.id) == [parent.id, stage.id, first.id, second.id, twin.id, other.id])
            #expect(rows.compactMap(\.title) == [stage.title, twin.title])
            let done = try outline(page, in: .completed)
            #expect(done.map(\.id) == [parent.id, stage.id, finished.id])
            #expect(done.compactMap(\.title) == [parent.title, stage.title])
            #expect(page.pending == planned.count && page.rows(in: .completed).map(\.id) == [finished.id])
            #expect(page.group(containing: parent.id) == .planned && page.group(containing: stage.id) == nil)
            #expect(page.group(containing: finished.id) == .completed)
        }
        let search = try personal.page(now: S.now, filter: .init(query: first.title))
        #expect(try outline(search, in: .planned).map(\.id) == [parent.id, stage.id, first.id])
        let tagged = try personal.page(now: S.now, filter: .init(tag: .tag(S.tag.id)))
        #expect(try outline(tagged, in: .planned).map(\.id) == [first.id])
        let untagged = try personal.page(now: S.now, filter: .init(tag: .untagged))
        #expect(untagged.hierarchy.parentTitle(of: first.id) == nil)
        #expect(untagged.hierarchy.parentTitle(of: second.id) == stage.title)
        let remoteOnly = try customer.page(now: S.now, filter: .init(folderID: S.folder.id))
        #expect(remoteOnly.pending == .zero && remoteOnly.hierarchy.isEmpty)

        var byParent = branch
        byParent.query = stage.title
        let matches = try customer.page(now: S.now, filter: byParent)
        #expect(matches.rows(in: .planned).map(\.id) == [first.id, second.id])
        #expect(matches.rows(in: .completed).map(\.id) == [finished.id])
        #expect(try outline(matches, in: .planned).compactMap(\.title) == [parent.title, stage.title])
        // Resume and reports also include the matching undated parent itself.
        #expect(try customer.resumableIDs(filter: byParent) == [first.id, second.id, stage.id])
        var reported = [UUID]()
        _ = try customer.visitReportItems(filter: byParent) { reported.append($0.id) }
        #expect(reported == [first.id, second.id, stage.id, finished.id])
        byParent.tag = .tag(S.tag.id)
        let taggedMatches = try customer.page(now: S.now, filter: byParent)
        #expect(try outline(taggedMatches, in: .planned).map(\.id) == [first.id])
        #expect(try customer.resumableIDs(filter: byParent) == [first.id])
    }

    private func draft(_ selection: Index.Filter, at date: Date = S.now) throws -> OmniEditDraft {
        try OmniEditDraft(target: selection.newTask(at: date), catalog: S.catalog([]),
                          items: [], version: UUID())
    }

    @Test func creationUsesSelectedIdentifiersAndMinuteOnlyAndLeavesTitleEditable() throws {
        let filter = Index.Filter(query: S.privateNote, project: .project(S.same.id), tag: .tag(S.tag.id))
        var draft = try draft(filter, at: S.now.addingTimeInterval(S.second))
        #expect(draft.before == nil && draft.id == nil && !draft.changed)
        #expect(draft.values.title.isEmpty && draft.values.planned == S.now)
        #expect(draft.values.projectID == S.same.id && draft.values.tagIDs == [S.tag.id])
        #expect(draft.values.due == nil && !draft.values.completed && draft.values.parentID == nil)
        #expect(throws: Problem.self) { try draft.change() }
        draft.values.title = S.source
        let change = try draft.change()
        #expect(change.note == nil && change.after.title == S.source && change.after.projectID == S.same.id)
    }

    @Test func allAndUnassignedCreateInInboxWithoutTagsAndOtherViewsKeepUnplannedDefault() throws {
        for filter in [Index.Filter(), .init(project: .inbox, tag: .untagged)] {
            let values = try draft(filter).values
            #expect(values.planned == S.now && values.projectID == nil && values.tagIDs.isEmpty)
        }
        let standard = try OmniEditDraft(target: .create(project: nil), catalog: S.catalog([]),
                                         items: [], version: UUID())
        #expect(standard.values.planned == nil)
    }

    @Test func creationRejectsRemovedSelectionAndInvalidDatesBeforeWriting() throws {
        #expect(throws: Problem.self) { try draft(.init(project: .project(S.absent))) }
        #expect(throws: Problem.self) { try draft(.init(tag: .tag(S.absent))) }
        #expect(throws: Problem.self) { try draft(.init(), at: Date(timeIntervalSince1970: .nan)) }
        #expect(throws: Problem.self) { try draft(.init(), at: PlanPolicy.earliest.addingTimeInterval(-S.second)) }
    }

    @Test func folderFilterCannotBecomeTheDestinationProject() throws {
        let branch = try draft(.init(folderID: S.folder.id))
        #expect(branch.values.projectID == nil && branch.values.parentID == nil)
        let scoped = try draft(.init(project: .project(S.first.id), tag: .tag(S.tag.id), folderID: S.folder.id))
        #expect(scoped.values.projectID == S.first.id && scoped.values.tagIDs == [S.tag.id])
    }

    @Test func folderMembershipUsesTheTreeAndKeepsLegacyTagsAndNestedProjects() throws {
        let nested = OmniCatalog.Folder(id: "nested", name: "交流", parentID: S.folder.id)
        let twin = OmniCatalog.Folder(id: "twin", name: S.folder.name, parentID: nil)
        let empty = OmniCatalog.Folder(id: "unused", name: "空文件夹", parentID: nil)
        let nestedProject = OmniCatalog.Project(id: "inside", name: S.first.name, folderID: nested.id)
        let other = OmniCatalog.Project(id: S.same.id, name: S.same.name, folderID: twin.id)
        let facet = PlanFacet(id: nestedProject.id, path: [S.folder.name, nested.name, nestedProject.name])
        let parent = S.task("parent", planned: S.today, project: facet)
        let child = S.task("child", project: facet, tags: [S.tag])
        let direct = S.task("direct", status: .done, completed: S.now, project: S.project)
        let rows = [child, parent, direct, S.task("outside", due: S.yesterday, project: S.twin, tags: [S.tag]),
                    S.task("inbox", due: S.now, tags: [S.tag])]
        let catalog = OmniCatalog(folders: [nested, twin, empty, S.folder],
                                  projects: [nestedProject, S.first, S.empty, other],
                                  taskIDs: rows.compactMap(\.remoteID), parents: ["child": "parent"])
        let index = try Index(catalog: catalog, items: rows)
        var filter = Index.Filter(folderID: S.folder.id)
        let branch = try index.page(now: S.now, filter: filter)
        #expect(!branch.unavailable && branch.pending == 2 && branch.completed == 1)
        #expect(Set(branch.projects.map(\.id)) == [S.first.id, S.empty.id, nestedProject.id])
        #expect(branch.projectLabel(other.id) == nil && branch.tagLabel(S.tag.id) != nil)
        #expect(branch.rows(in: .completed).map(\.item) == [direct])
        #expect(try outline(branch, in: .planned).map(\.id) == [parent.id, child.id])
        filter.project = .project(nestedProject.id)
        filter.tag = .tag(S.tag.id)
        filter.query = parent.title
        let narrowed = try index.page(now: S.now, filter: filter)
        #expect(narrowed.rows(in: .planned).map(\.item) == [child])
        #expect(narrowed.rows(in: .planned).first?.schedule?.inherited == true)
        #expect(try outline(narrowed, in: .planned).map(\.id) == [child.id])
        #expect(filter.clearingLocalFilters == Index.Filter(folderID: S.folder.id))
        let vacant = try index.page(now: S.now, filter: .init(folderID: empty.id))
        #expect(!vacant.unavailable && vacant.projects.isEmpty && vacant.pending == 0 && vacant.completed == 0)
        for project in [Index.Project.project(other.id), .inbox] {
            let stale = try index.page(now: S.now, filter: .init(project: project, folderID: S.folder.id))
            #expect(stale.projectUnavailable && !stale.folderUnavailable && stale.pending == 0 && stale.completed == 0)
        }
        let gone = try index.page(now: S.now, filter: .init(folderID: S.absent))
        #expect(gone.folderUnavailable && gone.projects.isEmpty && gone.pending == 0 && gone.completed == 0)
        #expect(throws: Problem.self) { try index.page(now: S.now, filter: .init(folderID: "")) }
        let all = try index.page(now: S.now)
        #expect(!all.unavailable && all.pending == 4 && all.completed == 1)
    }

    @Test func scopeCountsAndDestinationUseFilteredResultsAndStableIdentity() throws {
        let open = S.task(S.source, planned: S.today, due: S.yesterday, project: S.project)
        let done = S.task(S.inboxDone, status: .done, completed: S.today)
        let index = try S.index([open, done])
        let page = try index.page(now: S.now)
        #expect(OmniTodayScope.all.count(in: page) == Index.Group.allCases.filter {
            OmniTodayScope.all.includes($0)
        }.flatMap { page.rows(in: $0) }.count)
        #expect(OmniTodayScope.pending.count(in: page) == 1 && OmniTodayScope.completed.count(in: page) == 1)
        #expect(page.group(containing: open.id) == .overdue && page.group(containing: done.id) == .completed)
        #expect(!OmniTodayScope.pending.includes(.completed) && !OmniTodayScope.completed.includes(.planned))
        let inbox = try index.page(now: S.now, filter: .init(project: .inbox))
        #expect(inbox.group(containing: open.id) == nil && inbox.group(containing: done.id) == .completed)
    }

    @Test func priorityExclusionsAndHalfOpenLocalDay() throws {
        let rows = [
            S.task("today", planned: S.today, due: S.today),
            S.task("earlier", status: .doing, due: S.yesterday),
            S.task("later", due: S.last),
            S.task("exact", planned: S.today, due: S.now),
            S.task("local", planned: S.today, due: S.tomorrow),
            S.task("latePlan", planned: S.last),
            S.task("next", planned: S.tomorrow, due: S.tomorrow),
            S.task("unplanned"),
            S.task("finished", status: .done, planned: S.yesterday, due: S.yesterday, completed: S.today),
            S.task("extra", status: .done, completed: S.last),
            S.task("older", status: .done, planned: S.today, completed: S.yesterday),
            S.task("future", status: .done, planned: S.today, completed: S.tomorrow),
            S.task("unknown", status: .done, planned: S.today, due: S.yesterday),
            S.task("cancelled", status: .cancelled, planned: S.today, due: S.today),
            S.task("missing", planned: S.today, missing: true),
            PlanItem(title: "本机", planned: S.today),
            PlanItem(title: "文档", origin: .markdown, planned: S.today)
        ]
        let page = try S.index(rows).page(now: S.now)
        #expect(page.rows(in: .overdue).map(\.item.title) == ["earlier", "today"])
        #expect(page.rows(in: .dueToday).map(\.item.title) == ["exact", "later"])
        #expect(page.rows(in: .planned).map(\.item.title) == ["local", "latePlan"])
        #expect(page.rows(in: .completed).map(\.item.title) == ["extra", "finished"])
        let ids = Index.Group.allCases.flatMap { page.rows(in: $0).map(\.id) }
        #expect(page.pending == 6 && page.completed == 2)
        #expect(Set(ids).count == page.pending + page.completed && ids.count == Set(ids).count)
    }

    @Test func planSortUsesOnlyCurrentExactTimeAndStableSourceOrder() throws {
        let rows = [
            S.task("moved", planned: S.today, remote: S.yesterday),
            S.task("later", planned: S.today, remote: S.today),
            S.task("first", planned: S.today, remote: S.today),
            S.task("second", planned: S.today, remote: S.today),
            S.task("movedOut", planned: S.tomorrow, remote: S.today),
            S.task("cleared", remote: S.today),
            S.task("untimed", planned: S.today),
            S.task("zone", planned: S.today, remote: S.today)
        ]
        let times = ["moved": S.yesterday, "later": S.soon, "first": S.now, "second": S.now,
                     "movedOut": S.now, "cleared": S.now, "zone": S.tomorrow]
        let page = try S.index(rows, times: times).page(now: S.now)
        let planned = page.rows(in: .planned)
        #expect(planned.map(\.item.title) == ["first", "second", "later", "moved", "untimed", "zone"])
        #expect(planned.compactMap(\.plannedTime) == [S.now, S.now, S.soon])
        #expect(planned.compactMap(\.planned) == [S.now, S.now, S.soon, S.today, S.today, S.today])
    }

    @Test func inheritedPlanUsesAncestorTimeWithoutReplacingDeadlineOrCompletion() throws {
        let parent = S.task("parent", planned: S.today, remote: S.today)
        let child = S.task("child", status: .doing)
        let nested = S.task("nested", tags: [S.tag])
        let own = S.task("own", planned: S.tomorrow)
        let due = S.task("due", due: S.soon)
        let late = S.task("late", due: S.yesterday)
        let done = S.task("done", status: .done, completed: S.now)
        let cancelled = S.task("cancelled", status: .cancelled)
        let later = S.task("later", planned: S.today, remote: S.today)
        let rows = [later, parent, child, nested, own, due, late, done, cancelled]
        let parents = ["child": "parent", "nested": "child", "own": "parent", "due": "parent",
                       "late": "parent", "done": "parent", "cancelled": "parent"]
        let catalog = S.catalog(rows, parents: parents, times: ["parent": S.now, "later": S.soon])
        let index = try Index(catalog: catalog, items: rows.reversed())
        let page = try index.page(now: S.now)
        let planned = page.rows(in: .planned)
        #expect(planned.map(\.item) == [parent, child, nested, later])
        #expect(planned.compactMap(\.plannedTime) == [S.now, S.now, S.now, S.soon])
        #expect(planned.compactMap { $0.schedule?.inherited } == [false, true, true, false])
        #expect(page.rows(in: .dueToday).map(\.item) == [due])
        #expect(page.rows(in: .overdue).map(\.item) == [late])
        #expect(page.rows(in: .completed).map(\.item) == [done])
        for group in [Index.Group.dueToday, .overdue, .completed] {
            let rows = try outline(page, in: group)
            #expect(rows.map(\.id) == [parent.id] + page.rows(in: group).map(\.id))
            #expect(rows.compactMap(\.title) == [parent.title])
        }
        #expect(page.pending == 6 && page.completed == 1)
        let filtered = try index.page(now: S.now, filter: .init(tag: .tag(S.tag.id)))
        #expect(filtered.rows(in: .planned).map(\.item) == [nested])
        #expect(filtered.rows(in: .planned).first?.plannedTime == S.now)
        #expect(try index.page(now: S.tomorrow).rows(in: .planned).map(\.item) == [own])

        let personal = try Index.Personal(items: rows, catalog: catalog, enabled: true,
                                          preferences: .init(), origin: .omniFocus)
        let personalPage = try personal.page(now: S.now)
        let agenda = try TodayAgendaProjection(page: personalPage, now: S.now, version: UUID(), catalog: catalog,
                                               settings: .init())
        let target = try #require(agenda.destinations[nested.id]?.taskID)
        #expect(agenda.destinations[nested.id]?.detail.contains(child.title) == true)
        let narrowAgenda = try TodayAgendaProjection(page: filtered, now: S.now, version: UUID(), catalog: catalog,
                                                    settings: .init())
        #expect(narrowAgenda.destinations[nested.id]?.detail.contains(child.title) == false)
        #expect(personalPage.group(containing: target) == .planned)
        #expect(personalPage.group(containing: child.id) == .running)
        let tree = try personalPage.hierarchy.outline(for: personalPage.rows(in: .planned).map(\.item))
        #expect(tree.ancestors(of: target) == [parent.id, child.id])
        #expect(tree.rows.compactMap(\.title) == [child.title])
    }

    @Test func movedParentPassesTheDayWithoutAnObsoleteTime() throws {
        let parent = S.task("parent", planned: S.today, remote: S.yesterday)
        let child = S.task("child")
        let index = try S.index([parent, child], parents: ["child": "parent"], times: ["parent": S.yesterday])
        let page = try index.page(now: S.now)
        let row = try #require(page.rows(in: .planned).first { $0.id == child.id })
        #expect(row.schedule?.inherited == true && row.planned == S.today && row.plannedTime == nil)
        #expect(row.item.planned == nil && row.item.remotePlan == nil)
    }

    @Test func deadlineTimerAdvancesAtEqualityAndRollsOverAtLocalMidnight() throws {
        let rows = [S.task("due", due: S.now), S.task("later", due: S.soon),
                    S.task("next", due: S.tomorrow), S.task("plan", planned: S.today),
                    S.task("cancelled", status: .cancelled, due: S.last),
                    S.task("done", status: .done, due: S.last, completed: S.today)]
        let index = try S.index(rows)
        let exact = try index.page(now: S.now, filter: .init(query: "无结果"))
        #expect(exact.pending == 0 && exact.nextRefresh > S.now && exact.nextRefresh < S.soon)
        let after = try index.page(now: exact.nextRefresh)
        #expect(after.rows(in: .overdue).map(\.item.title) == ["due"])
        #expect(after.nextRefresh > S.soon && after.nextRefresh < S.tomorrow)
        let evening = try index.page(now: after.nextRefresh)
        #expect(evening.nextRefresh == S.tomorrow)
        let tomorrow = try index.page(now: evening.nextRefresh)
        #expect(tomorrow.rows(in: .dueToday).map(\.item.title) == ["next"])
        #expect(tomorrow.pending == 3 && tomorrow.completed == 0 && tomorrow.nextRefresh > S.tomorrow)
        let almostMidnight = S.tomorrow.addingTimeInterval(-S.second / 2)
        let last = try S.index([S.task("edge", due: almostMidnight)]).page(now: almostMidnight)
        #expect(last.nextRefresh == S.tomorrow)
        #expect(try S.index([]).page(now: S.now).nextRefresh == S.tomorrow)
    }

    @Test func projectAndTagSelectionsUseIndependentIDsAndNeverBroadenOnRemoval() throws {
        let rows = [S.task("first", planned: S.today, project: S.project, tags: [S.tag, S.another]),
                    S.task("same", planned: S.today, project: S.twin, tags: [S.tag]),
                    S.task("inbox", planned: S.today), S.task("plain", planned: S.today, project: S.project)]
        let index = try S.index(rows)
        let all = try index.page(now: S.now)
        #expect(all.projects.map(\.id) == [S.same.id, S.first.id, S.empty.id])
        #expect(all.tags.first == S.category && all.tags.count == 3)
        #expect(all.projectLabel(S.first.id)?.contains(S.first.id) == true)
        #expect(all.projectLabel(S.same.id) != all.projectLabel(S.first.id))
        #expect(all.tagLabel(S.tag.id) == S.tag.fullName)
        let chosen = try index.page(now: S.now, filter: .init(project: .project(S.project.id), tag: .tag(S.tag.id)))
        #expect(chosen.rows(in: .planned).map(\.item.title) == ["first"])
        #expect(chosen.projects == all.projects && chosen.tags == all.tags)
        let inbox = try index.page(now: S.now, filter: .init(project: .inbox, tag: .untagged))
        #expect(inbox.rows(in: .planned).map(\.item.title) == ["inbox"])
        #expect(try index.page(now: S.now, filter: .init(tag: .untagged)).pending == 2)
        #expect(try index.page(now: S.now, filter: .init(tag: .tag(S.category.id))).pending == 0)
        let empty = try index.page(now: S.now, filter: .init(project: .project(S.empty.id)))
        #expect(empty.pending == 0 && !empty.projectUnavailable)
        let lost = try index.page(now: S.now, filter: .init(project: .project(S.absent), tag: .tag(S.absent)))
        #expect(lost.pending == 0 && lost.completed == 0 && lost.tagUnavailable && lost.projectUnavailable)
        let lostTag = try index.page(now: S.now, filter: .init(project: .inbox, tag: .tag(S.absent)))
        #expect(lostTag.pending == 0 && lostTag.tagUnavailable && !lostTag.projectUnavailable)
    }

    @Test func searchUsesVisibleParentAndPathsWithoutLosingOffscreenChildren() throws {
        var child = S.task("clientAPI", planned: S.today, project: S.project, tags: [S.tag])
        child.note = S.privateNote
        let rows = [S.task("release", project: S.project), S.task("hidden", status: .cancelled, project: S.project),
                    child, S.task("outside", planned: S.tomorrow, project: S.project),
                    S.task("inbox", planned: S.today), S.task("dropped", status: .cancelled)]
        let index = try S.index(rows, parents: ["hidden": "release", "clientAPI": "hidden",
                                                "outside": "clientAPI", "dropped": "inbox"])
        for term in ["  api ", "RELEASE", S.folder.name, S.project.fullName, S.category.name, S.tag.fullName] {
            let page = try index.page(now: S.now, filter: .init(query: term))
            let row = try #require(page.rows(in: .planned).first)
            #expect(page.pending == 1 && row.id == child.id && row.parentTitle == "release" && row.hasChildren)
            #expect(try outline(page, in: .planned).map(\.id) == [child.id])
        }
        let inbox = try index.page(now: S.now, filter: .init(query: "收件箱"))
        #expect(inbox.rows(in: .planned).first?.hasChildren == false)
        for term in [S.privateNote, "hidden"] {
            #expect(try index.page(now: S.now, filter: .init(query: term)).pending == 0)
        }
    }

    @Test func completedOccurrenceDoesNotCollapseIntoOpenSeries() throws {
        let live = S.task(S.source, planned: S.today)
        var occurrence = S.task(S.occurrence, status: .done, completed: S.now)
        occurrence.reviewID = live.id
        occurrence.title = live.title
        let rows = [live, occurrence]
        var catalog = S.catalog(rows, parents: [S.occurrence: S.source])
        catalog.completionStates = [S.source: .init(repeating: true, past: false, modified: nil),
                                    S.occurrence: .init(repeating: false, past: true, modified: nil)]
        let page = try Index(catalog: catalog, items: rows).page(now: S.now)
        #expect(page.rows(in: .completed).map(\.id) == [occurrence.id])
        #expect(page.rows(in: .planned).map(\.id) == [live.id])
        #expect(try outline(page, in: .completed).map(\.id) == [occurrence.id])
        #expect(page.pending == 1 && page.completed == 1)
    }

    @Test func legacyTagsComeFromLiveTasksAndDateOnlySchedulesHaveNoClockTime() throws {
        let legacy = S.task("old", planned: S.today, tags: [S.tag], remote: S.today)
        let stale = S.task("missing", planned: S.today, tags: [S.another], missing: true)
        let index = try S.index([legacy, stale], times: nil)
        let page = try index.page(now: S.now, filter: .init(tag: .tag(S.tag.id)))
        #expect(page.tags == [S.tag] && page.pending == 1)
        let row = try #require(page.rows(in: .planned).first)
        #expect(row.plannedTime == nil && row.planned == S.today)
        let duplicate = PlanFacet(id: "matching", path: S.tag.path)
        let other = S.task("second", planned: S.today, tags: [duplicate])
        let samePath = try S.index([legacy, other], times: nil).page(now: S.now)
        #expect(samePath.tags == [S.tag, duplicate])
        #expect(samePath.tagLabel(S.tag.id) != samePath.tagLabel(duplicate.id))
        let conflict = S.task("other", tags: [PlanFacet(id: S.tag.id, path: S.another.path)])
        #expect(throws: Problem.self) { try S.index([legacy, conflict], times: nil) }
    }

    @Test func invalidCatalogInputsAndCancellationFailClosed() async throws {
        let item = S.task("task", planned: S.today)
        let index = try S.index([item])
        for filter in [Index.Filter(query: "a\nb"), .init(query: String(repeating: "字", count: PlannerLayout.filterLimit + 1)),
                       .init(project: .project("")), .init(tag: .tag("../"))] {
            #expect(throws: Problem.self) { try index.page(now: S.now, filter: filter) }
        }
        let badDate = Date(timeIntervalSince1970: .nan)
        #expect(throws: Problem.self) { try index.page(now: badDate) }
        #expect(throws: Problem.self) { try S.index([S.task("bad", due: badDate)]) }
        #expect(throws: Problem.self) { try S.index([item], parents: ["task": "task"]) }
        #expect(throws: Problem.self) { try S.index([item, S.task("task")]) }
        #expect(throws: Problem.self) { try S.index([item, S.task(S.occurrence)]) }
        var duplicate = item
        duplicate.remoteID = "another"
        #expect(throws: Problem.self) { try S.index([item, duplicate]) }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.page(now: S.now)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func maximumCatalogIsNotTruncatedAndEqualTimesStayInSourceOrder() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { S.task("item\($0)", due: S.now) }
        let index = try S.index(rows)
        let page = try index.page(now: S.now, filter: .init(query: "ITEM"))
        #expect(page.pending == PlanPolicy.maxRemote && page.rows(in: .dueToday).map(\.id) == rows.map(\.id))
        let tooMany = rows + [S.task("extra")]
        #expect(throws: Problem.self) { try S.index(tooMany) }
    }

    @Test("客户明确选择全部来源后按项目 ID 汇总，旧项目名不影响定位或本机写入")
    func customerSourcesUseCurrentProjectNamesAndIsolateActions() throws {
        let old = PlanFacet(id: S.first.id, path: ["旧分组", "旧名称"])
        let localTag = try PlanFacet.local("印刷校样")
        let local = PlanItem(title: S.source, planned: S.today, project: old, tags: [S.tag, localTag])
        let remote = S.task(S.source, planned: S.today, project: S.project, tags: [S.tag])
        let markdown = PlanItem(title: "原稿", origin: .markdown, planned: S.today, due: S.soon,
                                key: EntryKey(library: UUID(), document: UUID()), project: old,
                                markdown: .init(line: 1, text: S.privateNote, heading: nil))
        let unrelated = PlanFacet(id: S.absent, path: S.project.path)
        let rows = [remote, local, markdown, PlanItem(title: "同名项目", planned: S.today, project: unrelated),
                    PlanItem(title: "无项目", planned: S.today),
                    PlanItem(title: "取消", status: .cancelled, planned: S.today, project: old)]
        let index = try S.index(rows)
        let standard = try index.page(now: S.now, filter: .init(folderID: S.folder.id))
        #expect(standard.pending == 1 && standard.group(containing: remote.id) == .planned)
        #expect(standard.nextRefresh == S.tomorrow)
        var mixed = Index.Filter(customer: .init(folderID: S.folder.id, sources: .all))
        let all = try index.page(now: S.now, filter: mixed)
        #expect(all.pending == 3 && all.nextRefresh > S.soon && all.nextRefresh < S.tomorrow)
        #expect(all.group(containing: local.id) == .planned && all.group(containing: markdown.id) == .dueToday)
        let shown = Index.Group.allCases.flatMap { all.rows(in: $0) }
        #expect(shown.filter(\.canOpenOmniFocus).map(\.id) == [remote.id])
        let row = try #require(shown.first { $0.id == local.id })
        #expect(row.item == local && row.project == S.project && row.reportItem.project == S.project)
        #expect(row.schedule?.day == S.today && row.plannedTime == nil)
        mixed.tag = .tag(S.tag.id)
        mixed.query = S.project.fullName
        #expect(try index.page(now: S.now, filter: mixed).pending == 2)
        #expect(mixed.clearingLocalFilters == Index.Filter(folderID: S.folder.id, sources: .all))
        mixed.query = localTag.name
        #expect(try index.page(now: S.now, filter: mixed).rows(in: .planned).map(\.id) == [local.id])
        for hidden in [old.name, S.privateNote] {
            mixed.query = hidden
            #expect(try index.page(now: S.now, filter: mixed).pending == 0)
        }
        #expect(try index.page(now: S.now).pending == 1)
    }

    @Test("未指定客户、目录失效、跨来源标识冲突时不扩大范围")
    func mixedScopeFailsClosed() throws {
        let local = PlanItem(title: S.source, planned: S.today, project: S.project)
        let index = try S.index([local])
        #expect(throws: Problem.self) { try index.page(now: S.now, filter: .init(sources: .all)) }
        let missing = try index.page(now: S.now, filter: .init(folderID: S.absent, sources: .all))
        #expect(missing.unavailable && missing.pending == 0)
        let stale = try index.page(now: S.now, filter: .init(project: .project(S.absent),
                                                             folderID: S.folder.id, sources: .all))
        #expect(stale.projectUnavailable && stale.pending == 0)
        var duplicate = S.task(S.source, planned: S.today, project: S.project)
        duplicate.id = local.id
        #expect(throws: Problem.self) { try S.index([duplicate, local]) }
        var malformed = local
        malformed.due = Date(timeIntervalSinceReferenceDate: .nan)
        #expect(throws: Problem.self) { try S.index([malformed]) }
    }
}
