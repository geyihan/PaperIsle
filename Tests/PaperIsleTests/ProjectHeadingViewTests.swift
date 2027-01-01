import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@Suite("项目分节与计划页面")
struct ProjectHeadingViewTests {
    private enum Sample {
        static let project = "日常练习", tag = "优先", heading = "预习材料", renamed = "后续复核"
        static let parent = "第一个单元", child = "整理笔记", peer = "预览课件"
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_HEADING_PREVIEW"] == "1"
        static let folder = ".build/heading-preview", create = "create.png", manage = "manage.png"
        static let projectCreate = "project-create.png", projectManage = "project-manage.png"
        static let settle = Duration.milliseconds(250)
    }

    private let project: PlanFacet
    private let tag: PlanFacet
    private let parent: PlanItem
    private let child: PlanItem
    private let peer: PlanItem
    private let headings: ProjectHeadings
    private var items: [PlanItem] { [parent, child, peer] }

    init() throws {
        project = try .local(Sample.project)
        tag = try .local(Sample.tag)
        parent = PlanItem(title: Sample.parent, project: project, tags: [tag])
        child = PlanItem(title: Sample.child, project: project, tags: [tag], localParentID: parent.id)
        peer = PlanItem(title: Sample.peer, project: project, tags: [tag])
        headings = try ProjectHeadings().applying(.create(Sample.heading, member: child.reviewIdentity), in: project.id)
    }

    private func page(_ value: ProjectHeadings?, mode: PlanQuadrantGroupMode = .project,
                      query: String = "", tagged: Bool = true, railQuery: String = "") throws -> PlanQuadrantPage {
        let config = PlanQuadrantConfig(tagIDs: tagged ? [.q1: tag.id] : [:], groupMode: mode, horizon: .allActive)
        let request = PlanRequest(version: UUID(), restricted: false, filter: PlanFilter(), omniEnabled: false,
                                  projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                  zone: .current, today: PlanPolicy.calendar.startOfDay(for: .now),
                                  timeline: false, backlog: .unscheduled)
        let input = PlanQuadrantPage.Input(request: request, config: config, query: query, railQuery: railQuery)
        return try PlanQuadrantPage(input: input, items: items, preferences: .init(projectHeadings: value),
                                    catalog: nil, dependencies: [], pending: false)
    }

    @Test("按项目拆分不增加任务，改名保留折叠标识，上级跨分节仍能定位")
    func sections() throws {
        let page = try page(headings)
        let card = try #require(page.cards[.q1])
        #expect(card.count == items.count)
        #expect(card.sections.count == 2)
        let section = try #require(card.sections.first)
        let row = try #require(section.rows.first)
        #expect(section.title?.contains(Sample.heading) == true)
        #expect(row.item == child && row.depth == .zero)
        #expect(page.parentCaption(for: row) == parent.title)
        #expect(Set(card.sections.flatMap { $0.rows.map(\.id) }) == Set(items.map(\.id)))
        let id = try #require(headings.heading(for: child)?.id)
        let renamed = try headings.applying(.rename(id, Sample.renamed), in: project.id)
        let changed = try #require(try self.page(renamed).cards[.q1]?.sections.first)
        #expect(changed.id == section.id && changed.title?.contains(Sample.renamed) == true)
        let together = try headings.applying(.assign(parent.reviewIdentity, to: id), in: project.id)
        let branch = try #require(try self.page(together).cards[.q1]?.sections.first)
        #expect(branch.rows.map(\.id) == [parent.id, child.id])
        #expect(branch.visibleRows(folded: [parent.id]).map(\.id) == [parent.id])
    }

    @Test("筛选只显示命中的任务，平铺和按截止日的顺序、未分级范围不变")
    func filters() throws {
        for mode in [PlanQuadrantGroupMode.flat, .dueDate] {
            let previous = try page(nil, mode: mode).cards[.q1]?.sections
            let current = try page(headings, mode: mode).cards[.q1]?.sections
            #expect(previous?.map(\.id) == current?.map(\.id))
            #expect(previous?.flatMap { $0.rows.map(\.id) } == current?.flatMap { $0.rows.map(\.id) })
        }
        let found = try page(headings, query: Sample.heading)
        #expect(Set(found.rows.keys) == [child.id])
        let rail = try page(headings, tagged: false, railQuery: Sample.heading)
        #expect(rail.rail.sections.flatMap { $0.rows.map(\.id) } == [child.id])
        #expect(try page(headings, query: Sample.renamed).rows.isEmpty)
    }

    @Test("看板搜索和预览使用分节名，不改动列、父级、键盘次序和项目统计")
    func boardAndProgress() throws {
        func board(_ values: ProjectHeadings?, filter: PlanFilter = .init()) throws -> TaskBoardScope {
            try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false,
                               preferences: .init(projectHeadings: values), filter: filter, now: .now)
        }
        let scope = try board(headings)
        let card = try #require(scope.cards[child.reviewIdentity])
        #expect(card.parent == parent.title)
        let peek = TaskBoardCardPeekData(row: card, detail: nil)
        #expect(peek.project == project.fullName + PlanPolicy.separator + Sample.heading)
        let before = try TaskBoardProjection(scope: board(nil), state: .init())
        let current = try TaskBoardProjection(scope: scope, state: .init())
        #expect(before.location == current.location)
        #expect(try TaskBoardKeyboardLayout(projection: current) == TaskBoardKeyboardLayout(projection: before))
        let found = try TaskBoardProjection(scope: scope, state: .init(), query: Sample.heading)
        #expect(found.displayed == [child.reviewIdentity])
        var excluded = PlanFilter()
        excluded.source = .markdown
        let hidden = try board(headings, filter: excluded)
        #expect(hidden.cards[child.reviewIdentity]?.headingTitle == nil)
        #expect(try TaskBoardProjection(scope: hidden, state: .init(), query: Sample.heading).displayed.isEmpty)
        let progress = try PlanProjectProgress(items: items, preferences: .init(projectHeadings: headings), filter: .init())
        #expect(progress.rows.count == 1 && progress.rows.first?.count == items.count)
        #expect(progress.rows.first?.remaining.count == items.count)
    }

    @MainActor @Test("新建、管理和跨分节父子清单能渲染，渲染期间不写入")
    func rendering() async throws {
        let current = try #require(headings.heading(for: child))
        let display = try headings.applying(.create(Sample.renamed, member: nil), in: project.id)
        let cases = [(true, true, Sample.create), (true, false, Sample.manage),
                     (false, true, Sample.projectCreate), (false, false, Sample.projectManage)]
        for (fromTask, creating, filename) in cases {
            let editor = ProjectHeadingEditor(projectName: project.fullName, taskTitle: fromTask ? child.title : nil,
                headings: !fromTask && creating ? [] : display.headings(in: project.id),
                selected: fromTask ? current.id : nil, member: fromTask ? child.reviewIdentity : nil,
                startCreating: creating) { _ in
                    Issue.record("渲染时不应提交分节变更")
                }
            let host = NSHostingView(rootView: editor.paperTint().environment(\.colorScheme, .light))
            let size = host.fittingSize
            #expect(size.width.isFinite && size.width > .zero && size.height.isFinite && size.height > .zero)
            if Sample.export {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.contentView = nil; window.close() }
                try await Task.sleep(for: Sample.settle)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                let folder = URL(fileURLWithPath: Sample.folder, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appending(path: filename), options: .atomic)
            }
        }
        let hierarchy = try PlannerListHierarchy(items: items, catalog: nil)
        let view = VStack {
            ProjectHeadingRows(items, project: project.id, headings: headings, hierarchy: hierarchy, item: \.self) {
                Text(verbatim: $0.title)
            }
        }
        let list = NSHostingView(rootView: view)
        #expect(list.fittingSize.height > .zero)
    }
}
