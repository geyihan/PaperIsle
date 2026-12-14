import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("统一任务创建入口与项目预填")
struct PlanCreationTests {
    private enum Sample {
        static let folder = OmniCatalog.Folder(id: "books", name: "图书", parentID: nil)
        static let branch = OmniCatalog.Folder(id: "spring", name: "春季", parentID: folder.id)
        static let first = OmniCatalog.Project(id: "novel", name: "校样", folderID: branch.id)
        static let other = OmniCatalog.Project(id: "poems", name: "校样", folderID: branch.id)
        static let outside = OmniCatalog.Project(id: "other", name: "校样", folderID: nil)
        static let tag = PlanFacet(id: "proof", path: ["校对"])
        static let subtag = PlanFacet(id: "review", path: ["校对", "复核"])
        static let catalog = OmniCatalog(folders: [folder, branch], projects: [first, other, outside],
            taskIDs: [], parents: [:], tags: [tag, subtag], plannedDates: [:], displayOnly: [])
        static let title = "核对书目", note = "仅本机", retired = "retired"
        static let date = DateComponents(year: 2026, month: 12, day: 17)
        static let clock = Date(timeIntervalSince1970: 1_800_000_041)
        static let day = PlanPolicy.calendar.startOfDay(for: clock)
    }
    private typealias S = Sample

    private func resolve(_ input: PlanCreationRequest, _ group: PlanGroup = .project,
                         items: [PlanItem] = []) throws -> PlanCreationDraft {
        try input.resolve(items: items, preferences: PlanPreferences(group: group), catalog: S.catalog,
                          enabled: true, now: S.clock)
    }

    @Test("点击日期按当地自然日预填，同名项目取最新路径和标识，空项目可选")
    func selected() throws {
        let date = try #require(PlanPolicy.calendar.date(from: S.date))
        let stale = PlanFacet(id: S.first.id, path: [S.title])
        let request = PlanCreationRequest(version: UUID(), day: date, filter: PlanFilter(selected: [S.first.id]))
        let draft = try resolve(request, items: [PlanItem(title: S.title, project: stale)])
        #expect(!draft.useOmni)
        #expect(draft.local.item.project?.path == [S.folder.name, S.branch.name, S.first.name])
        #expect(draft.local.item.planned == date)
        let remote = try #require(draft.omni)
        #expect(remote.values.projectID == S.first.id)
        #expect(remote.version == request.version)
        let label = OmniFacetList.projectLabel(S.first.id, in: remote.projects, required: true, labels: remote.projectLabels)
        #expect(label.contains(S.first.id))
        let project = try #require(draft.local.item.project)
        let localLabel = try #require(draft.local.projectLabels?.fullLabel(for: project))
        #expect(localLabel != draft.local.project)
        let planned = try #require(remote.values.planned)
        let calendar = PlanPolicy.calendar
        #expect(calendar.isDate(planned, inSameDayAs: date))
        #expect(calendar.dateComponents([.hour, .minute], from: planned) == calendar.dateComponents([.hour, .minute], from: S.clock))
        #expect(calendar.component(.second, from: planned) == .zero)
        let all = try resolve(.init(version: UUID(), day: nil))
        #expect(Set(all.local.projects.map(\.id)) == Set(S.catalog.projects.map(\.id)))
    }

    @Test("文件夹限定到下级项目，拒绝空选择、越界项目和过期筛选")
    func folder() throws {
        let scope = OmniCustomerScope(folderID: S.folder.id, tagID: S.tag.id)
        var request = PlanCreationRequest(version: UUID(), day: nil, filter: PlanFilter(customer: scope))
        let draft = try resolve(request)
        #expect(draft.useOmni)
        #expect(Set(draft.local.projects.map(\.id)) == [S.first.id, S.other.id])
        #expect(draft.omni?.needsProjectSelection == true)
        #expect(draft.local.item.tags == [S.tag])
        var form = draft.local
        form.item.title = S.title
        #expect(throws: Problem.self) { try form.checked() }
        form.item.project = PlanFacet(id: S.outside.id, path: [S.outside.name])
        form.project = S.outside.name
        #expect(throws: Problem.self) { try form.checked() }
        form.item.project = form.projects.first
        form.project = try #require(form.item.project?.fullName)
        let chosen = try form.checked()
        #expect(chosen.project == form.projects.first)
        request.ganttProjects = [S.outside.id]
        #expect(throws: Problem.self) { try resolve(request) }
        request.ganttProjects = [S.first.id, S.retired]
        #expect(throws: Problem.self) { try resolve(request) }
        request.filter.customer?.folderID = S.retired
        #expect(throws: Problem.self) { try resolve(request) }
    }

    @Test("甘特图工具栏多选需确认，项目行与日历取交集，未排期不自动安排今天")
    func timeline() throws {
        let selection: Set<String> = [S.first.id, S.other.id]
        var input = PlanCreationRequest(version: UUID(), day: nil, filter: PlanFilter(scope: .unscheduled,
                                       source: .omniFocus, selected: selection), ganttProjects: selection)
        let draft = try resolve(input)
        #expect(draft.useOmni && draft.local.requiresProject)
        #expect(draft.local.item.project == nil)
        #expect(draft.omni?.values.projectID == nil)
        #expect(draft.local.item.planned == nil && draft.omni?.values.planned == nil)
        input.ganttProjects = [S.other.id]
        let row = try resolve(input)
        #expect(row.local.item.project?.id == S.other.id)
        #expect(row.omni?.values.projectID == S.other.id)
        input.ganttProjects = [S.outside.id]
        #expect(throws: Problem.self) { try resolve(input) }
    }

    @Test("日历同时选中无项目和具体项目，从甘特图收件箱的新建不能落入另一个项目")
    func unassignedIntersection() throws {
        let input = PlanCreationRequest(version: UUID(), day: S.day,
            filter: PlanFilter(selected: [S.first.id, PlanProjection.unassigned]),
            ganttProjects: [GanttProjection.unassignedKey(for: .omniFocus)])
        let draft = try resolve(input)
        let remote = try #require(draft.omni)
        #expect(draft.useOmni && remote.values.projectID == nil && !remote.requiresProject)
        #expect(draft.local.item.project == nil)
    }

    @Test("标签按标识赋值，隐藏、合并标签组和多选不推断子标签")
    func tag() throws {
        var input = PlanCreationRequest(version: UUID(), day: nil, filter: PlanFilter(selected: [S.tag.id]))
        let tag = try resolve(input, .tag)
        #expect(tag.local.item.tags == [S.tag])
        #expect(tag.omni?.values.tagIDs == [S.tag.id])
        let hidden = try input.resolve(items: [], preferences: .init(hidden: [S.tag.id]), catalog: S.catalog, enabled: true)
        #expect(hidden.local.item.tags.isEmpty)
        input.filter.selected.insert(S.subtag.id)
        let multiple = try resolve(input, .tag)
        #expect(multiple.local.item.tags.isEmpty)
        let parent = try #require(PlanTagTree([], catalogTags: S.catalog.tags ?? []).parent[S.subtag.id])
        input.filter.selected = [parent]
        let group = try input.resolve(items: [], preferences: .init(collapsed: [parent]), catalog: S.catalog, enabled: true)
        #expect(group.omni?.values.tagIDs == [])
        input.filter.customer = .init(folderID: S.branch.id, projectID: S.first.id, tagID: S.tag.id)
        input.filter.selected = [S.subtag.id]
        let combined = try resolve(input, .tag)
        #expect(combined.omni?.values.tagIDs == [S.tag.id, S.subtag.id])
        #expect(combined.omni?.values.projectID == S.first.id)
    }

    @Test("切换保留通用字段、精确时间和独立草稿，备注与本地标签从不外发")
    func switching() throws {
        var draft = try resolve(.init(version: UUID(), day: S.day))
        var form = draft.local
        form.item.title = S.title
        form.item.note = S.note
        form.item.extra = true
        form.item.due = S.clock
        form.tags = S.note
        try draft.switchToOmni(form)
        var remote = try #require(draft.omni)
        #expect(remote.values.title == S.title && remote.values.due == S.clock)
        #expect(remote.values.tagIDs.isEmpty && !remote.values.completed)
        remote.values.title = S.first.name
        let next = try #require(PlanPolicy.calendar.date(from: S.date))
        remote.values.planned = next
        remote.values.tagIDs = [S.tag.id]
        remote.selectProject(S.other.id)
        draft.switchToLocal(remote)
        #expect(draft.local.item.title == S.first.name && draft.local.item.note == S.note)
        #expect(draft.local.tags == S.note && draft.local.item.extra)
        #expect(draft.local.item.project == nil && draft.local.item.tags.isEmpty)
        try draft.switchToOmni(draft.local)
        #expect(draft.omni?.values == remote.values)
    }

    @Test("仅本地项目绝不按同名映射到外部，未核对写入与停用扩展保留本地创建")
    func unavailable() throws {
        let project = try PlanFacet.local(S.first.name)
        let input = PlanCreationRequest(version: UUID(), day: nil, projectID: project.id)
        let local = try resolve(input, items: [PlanItem(title: S.title, project: project)])
        #expect(local.local.item.project == project && local.omni == nil)
        let remote = PlanCreationRequest(version: UUID(), day: nil, preferOmni: true)
        for enabled in [false, true] {
            var draft = try remote.resolve(items: [], preferences: .init(), catalog: S.catalog,
                                           enabled: enabled, pending: enabled)
            #expect(draft.useOmni && draft.omni == nil && draft.unavailable != nil)
            draft.switchToLocal(nil)
            #expect(!draft.useOmni)
        }
    }

    @Test("未分配与收件箱来源独立，过期日期、无效输入及伪造文档草稿拒绝创建")
    func inputs() throws {
        for origin in [PlanOrigin.local, .omniFocus] {
            let input = PlanCreationRequest(version: UUID(), day: nil, ganttProjects: [GanttProjection.unassignedKey(for: origin)])
            let draft = try resolve(input)
            #expect(draft.useOmni == (origin == .omniFocus))
            #expect(!draft.local.requiresProject && draft.omni?.values.projectID == nil)
        }
        for input in [PlanCreationRequest(version: UUID(), day: .distantPast),
                      .init(version: UUID(), day: nil, projectID: ""),
                      .init(version: UUID(), day: nil, tagID: S.retired),
                      .init(version: UUID(), day: nil, seed: PlanItem(title: S.title))] {
            #expect(throws: Problem.self) { try resolve(input) }
        }
    }
}
