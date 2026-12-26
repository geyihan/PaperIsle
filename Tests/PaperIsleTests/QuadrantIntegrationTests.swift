import Foundation
import SwiftUI
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限筛选、来源和交互")
struct QuadrantIntegrationTests {
    let parent = PlanFacet(id: "priority", path: ["标签组"])
    let one = PlanFacet(id: "one", path: ["标签组", "重要且紧急"])
    let two = PlanFacet(id: "two", path: ["标签组", "重要不紧急"])
    let tag = PlanFacet(id: "work", path: ["工作"])
    let config = PlanQuadrantConfig(parentTagID: "priority", tagIDs: [.q1: "one", .q2: "two"])
    let project = PlanFacet(id: "project", path: ["范围", "项目"])

    private func catalog() -> OmniCatalog {
        OmniCatalog(folders: [.init(id: "folder", name: "范围", parentID: nil)],
            projects: [.init(id: project.id, name: project.name, folderID: "folder")],
            taskIDs: [], parents: [:], tags: [parent, one, two, tag], plannedDates: [:], displayOnly: [],
            mutuallyExclusiveTagIDs: [parent.id], droppedTagIDs: [])
    }

    @Test func inactiveTagsDoNotDisplaceExistingSelections() throws {
        var directory = catalog()
        let local = try PlanFacet.local("其他")
        let previous = [local.id, one.id]
        for blocked in [two.id, parent.id] {
            directory.droppedTagIDs = [blocked]
            #expect(directory.selectingTag(previous + [two.id], replacing: previous) == previous)
            #expect(throws: (any Error).self) {
                try directory.checkLocalTagChanges([two.id, local.id], replacing: previous)
            }
            try directory.checkLocalTagChanges(previous + [tag.id], replacing: previous)
        }
        directory.droppedTagIDs = []
        let partial = PlanQuadrantConfig(parentTagID: parent.id, tagIDs: [.q1: one.id])
        let existing = PlanItem(title: "互斥组另一项", tags: [two, local])
        let next = try #require(try partial.rewritten([two.id, local.id], target: .q1))
        #expect(throws: (any Error).self) {
            try directory.checkLocalTagChanges(next, replacing: [two.id, local.id])
        }
        let request = PlanCreationRequest(version: UUID(), day: nil, filter: .init(selected: [two.id]), quadrant: .q1)
        let prefs = PlanPreferences(quadrantConfig: partial)
        #expect(throws: (any Error).self) {
            try request.resolve(items: [existing], preferences: prefs, catalog: directory, enabled: true)
        }
        directory.mutuallyExclusiveTagIDs = []
        try directory.checkLocalTagChanges(next, replacing: [two.id, local.id])
        try prefs.checkEditedTags([one], replacing: [], catalog: directory)
        directory.tags?.removeAll { $0.id == one.id }
        for source in [directory, nil] {
            #expect(throws: (any Error).self) { try prefs.checkEditedTags([one], replacing: [], catalog: source) }
            try prefs.checkEditedTags([one, local], replacing: [one], catalog: source)
            try prefs.checkEditedTags([], replacing: [one], catalog: source)
        }
    }

    @Test func exactIDsFilterCustomerWorkAndSearch() throws {
        let directory = catalog()
        let inside = PlanItem(title: "跟进", project: project, tags: [tag, two])
        let outside = PlanItem(title: "跟进", tags: [tag, two])
        let other = PlanItem(title: "另一个", project: project, tags: [tag, two])
        var preferences = PlanPreferences(quadrantConfig: config)
        preferences.workScope.includedFolders = ["folder"]
        let filter = PlanFilter(selected: [tag.id], customer: .init(folderID: "folder", sources: .all))
        let tasks = [inside, outside, other]
        let page = try PlanQuadrantProjection.build(items: tasks, preferences: preferences, filter: filter,
            catalog: directory, config: config, query: "跟进")
        #expect(page.buckets[.q2]?.map(\.id) == [inside.id])
        #expect(page.unassigned.isEmpty)
        #expect(throws: (any Error).self) {
            try PlanQuadrantProjection.build(items: tasks, preferences: preferences, filter: filter,
                                              catalog: nil, config: config, omniEnabled: false)
        }
        let request = PlanCreationRequest(version: UUID(), day: nil, filter: filter, quadrant: .q2)
        let draft = try request.resolve(items: tasks, preferences: preferences, catalog: directory, enabled: true)
        #expect(draft.local.item.tags.map(\.id) == [tag.id, two.id])
        #expect(draft.local.item.project?.id == project.id)
        #expect(draft.omni?.values.tagIDs == [tag.id, two.id])
        var conflict = request
        conflict.filter.selected = [one.id]
        #expect(throws: (any Error).self) {
            try conflict.resolve(items: tasks, preferences: preferences, catalog: directory, enabled: true)
        }
        #expect(directory.selectingTag(["work", "one", "two"], replacing: ["work", "one"]) == ["work", "two"])
        #expect(throws: (any Error).self) { try directory.checkTagSelection(["one", "two"]) }
    }

    @Test func searchUsesCurrentDirectoryAndKeepsOriginalItem() throws {
        let old = PlanItem(title: "跟进", project: PlanFacet(id: project.id, path: ["旧项目"]),
                           tags: [PlanFacet(id: two.id, path: ["旧标签"])])
        for query in ["项目", "重要不紧急", "旧标签", "旧项目"] {
            let result = try PlanQuadrantProjection.build(items: [old], preferences: .init(), filter: .init(),
                catalog: catalog(), config: config, query: query)
            let records = result.buckets[.q2]?.map(\.item) ?? []
            #expect(records == (query.hasPrefix("旧") ? [] : [old]))
        }
    }

    @Test func historicalSubtreesAndProtectedTitles() throws {
        let directory = catalog()
        var remote = OmniCatalog(folders: directory.folders, projects: directory.projects,
            taskIDs: ["past", "child", "active"], parents: ["child": "past"],
            tags: directory.tags, plannedDates: [:], displayOnly: ["active"])
        remote.completionStates = [
            "past": .init(repeating: false, past: true, modified: nil),
            "child": .init(repeating: false, past: false, modified: nil),
            "active": .init(repeating: true, past: false, modified: nil)
        ]
        let tasks = remote.taskIDs.map {
            PlanItem(title: "任务", origin: .omniFocus, project: project, tags: [two], remoteID: $0)
        }
        let filter = PlanFilter(customer: .init(folderID: "folder"))
        let page = try PlanQuadrantProjection.build(items: tasks, preferences: .init(), filter: filter,
            catalog: remote, config: config)
        #expect(page.buckets[.q2]?.compactMap(\.item.remoteID) == ["active"])
        let index = try PlanQuadrantDirectory(items: tasks, preferences: .init(), catalog: remote, filter: filter)
        #expect(index.choices.contains(two) && index.groups.contains(parent))
        let active = try #require(tasks.last)
        #expect(throws: (any Error).self) {
            try OmniEditDraft(target: .edit(active), catalog: remote, items: tasks, version: UUID())
        }
    }

    @Test func invalidOrInvisibleBranchesCannotSupplyContextOrWriteTargets() throws {
        var root = PlanItem(title: "上级", tags: [one])
        let child = PlanItem(title: "公开子项", localParentID: root.id)
        func page(_ items: [PlanItem]) throws -> PlanQuadrantProjection {
            try PlanQuadrantProjection.build(items: items, preferences: .init(), filter: .init(),
                                             catalog: nil, config: config, query: child.title)
        }
        let match = try page([root, child])
        #expect(match.buckets[.q1]?.map(\.id) == [child.id])
        #expect(match.buckets[.q1]?.first?.inherited == true)
        #expect(match.buckets[.q1]?.first?.item == child)
        root.status = .cancelled
        let dropped = try page([root, child])
        #expect(dropped.unassigned.first?.id == child.id)
        #expect(dropped.unassigned.first?.parentID == nil)
        root.status = .todo
        root.project = project
        #expect(throws: (any Error).self) { try page([root, child]) }
        root.project = nil
        root.localParentID = child.id
        #expect(throws: (any Error).self) { try page([root, child]) }
        #expect(throws: (any Error).self) { try page([child]) }
    }

    private func sample() throws -> PlanQuadrantPage {
        let version = UUID()
        let request = PlanRequest(version: version, restricted: false, filter: PlanFilter(), omniEnabled: true,
            projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(), zone: .current,
            today: PlanPolicy.calendar.startOfDay(for: .now), timeline: false, backlog: .unscheduled)
        let input = PlanQuadrantPage.Input(request: request, config: config, query: "", railQuery: "")
        let items = [PlanItem(title: "活动", tags: [one, two]),
                     PlanItem(title: "完成", status: .done, completed: .now, tags: [one]),
                     PlanItem(title: "普通"), PlanItem(title: "待细化", tags: [parent])]
        return try PlanQuadrantPage(input: input, items: items, preferences: .init(quadrantConfig: config),
                                    catalog: catalog(), dependencies: [], pending: false)
    }

    @Test func dragSessionAndUnassignedBoundaries() throws {
        let page = try sample()
        #expect(page.rail.count == 2 && page.rail.sections.first?.title == "待细化")
        let narrowed = PlanQuadrantPage.Input(request: page.input.request, config: page.config,
                                               query: "", railQuery: "普通")
        let subset = try PlanQuadrantPage(input: narrowed, items: Array(page.rows.values), preferences: .init(),
                                           catalog: catalog(), dependencies: [], pending: false, previous: page)
        #expect(subset.rail.count == 1 && subset.cards[.q1]?.count == 1)
        let card = try #require(page.cards[.q1])
        #expect(card.count == 1 && card.sections.last?.completed == true)
        let row = try #require(card.sections.first?.rows.first)
        #expect(row.conflict)
        let version = page.input.request.version
        let session = UUID()
        let payload = PlanDragPayload(sessionID: session, storeGeneration: version, taskID: row.id, fromBacklog: false)
        #expect(try page.resolve(payload, session: session, version: version) == row.item)
        let envelope = try JSONEncoder().encode(PlanQuadrantTransfer(quadrantTask: payload))
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PlanDragPayload.self, from: envelope) }
        #expect(throws: (any Error).self) { try page.resolve(payload, session: UUID(), version: version) }
        #expect(throws: (any Error).self) { try page.resolve(payload, session: session, version: UUID()) }
        let other = PlanDragPayload(sessionID: session, storeGeneration: version, taskID: UUID(), fromBacklog: false)
        #expect(throws: (any Error).self) { try page.resolve(other, session: session, version: version) }
    }

    @MainActor @Test func cardAndSettingsHaveBoundedNativeLayouts() throws {
        let page = try sample()
        let data = try #require(page.cards[.q1])
        for style in PaperStyle.allCases {
            for mode in [ColorScheme.light, .dark] {
                let view = PlanQuadrantCard(quadrant: .q1, sections: data.sections, count: data.count, issue: nil,
                    canCreate: true, showInline: false, create: {}, configure: {}, drop: { _ in false },
                    taskRow: { AnyView(Text($0.item.title)) }, position: .constant(.init()))
                    .environment(\.paperStyle, style).environment(\.colorScheme, mode)
                for size in [CGSize(width: 318, height: 176), CGSize(width: 648, height: 354)] {
                    let renderer = ImageRenderer(content: view)
                    renderer.proposedSize = ProposedViewSize(size)
                    var bounds: CGSize?
                    renderer.render { value, _ in bounds = value }
                    #expect(bounds == size)
                }
                let configSheet = PlanQuadrantConfigSheet(page: page, createGroup: false, canBuild: true,
                    catalog: catalog(), save: { _ in }, submit: { _ in })
                    .environment(\.paperStyle, style).environment(\.colorScheme, mode)
                let panel = NSHostingView(rootView: configSheet)
                #expect(panel.fittingSize.width <= PlanQuadrantUI.sheet)
            }
        }
    }
}
