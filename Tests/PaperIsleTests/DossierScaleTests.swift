import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("会前简报与项目档案的混合来源容量边界")
struct DossierScaleTests {
    private typealias Timeline = ProjectDossierTimeline
    private typealias F = Sample

    private enum Sample {
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let now = day.addingTimeInterval(OmniTodayIndex.afterDeadline)
        static let earlier = day.addingTimeInterval(-OmniTodayIndex.afterDeadline)
        static let folder = OmniCatalog.Folder(id: "customer", name: "示例客户", parentID: nil)
        static let otherFolder = OmniCatalog.Folder(id: "outside", name: folder.name, parentID: nil)
        static let project = OmniCatalog.Project(id: ActionFixture.facet.id, name: ActionFixture.facet.name,
                                                 folderID: folder.id, status: .active)
        static let other = OmniCatalog.Project(id: "other", name: project.name, folderID: otherFolder.id, status: .active)
        static let facet = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let outside = PlanFacet(id: other.id, path: facet.path)
        static let parent = "parent", excluded = "excluded", prefix = "leaf_"
        static let reason = "合成撤排"
        static let moves = [PlanMove(from: day, to: nil, reason: reason, at: day)]
        static let latest = [PlanMove(from: day, to: nil, reason: reason, at: now)]

        static func remote(_ key: String, in scope: PlanFacet = facet) -> PlanItem {
            var item = ActionFixture.item(key)
            item.project = scope
            item.status = .done
            item.completed = day
            item.milestone = true
            return item
        }

        static func local(_ key: String, in scope: PlanFacet = facet) -> PlanItem {
            PlanItem(title: key, original: day, due: day, project: scope, moves: moves, milestone: true)
        }
    }

    @Test("同一批满额计划只统计目标客户末级任务，预览截断仍保留末尾的最紧急事项和最新事件")
    func mixedArchive() throws {
        let remoteParent = F.remote(F.parent), localParent = F.local(F.parent)
        let parents = [remoteParent, localParent]
        let outside = [F.remote(F.excluded, in: F.outside), F.local(F.excluded, in: F.outside)]
        var items = parents + outside
        items.reserveCapacity(PlanPolicy.maxItems)
        let remoteCount = PlanPolicy.maxRemote - items.compactMap(\.remoteID).count
        let localCount = PlanPolicy.maxItems - items.count - remoteCount
        try #require(remoteCount > .zero && localCount > .zero)
        let child = F.prefix + String(Int.zero)
        for index in Int.zero..<remoteCount {
            items.append(F.remote(F.prefix + String(index)))
        }
        let localIndices = Int.zero..<localCount
        for index in localIndices {
            var item = F.local(F.prefix + String(index))
            if index == localIndices.first { item.localParentID = localParent.id }
            if index == localIndices.last {
                item.due = F.earlier
                item.moves = F.latest
            }
            items.append(item)
        }
        let tail = try #require(items.last)
        let catalog = OmniCatalog(folders: [F.folder, F.otherFolder], projects: [F.project, F.other],
                                  taskIDs: items.compactMap(\.remoteID), parents: [child: F.parent])
        #expect(items.count == PlanPolicy.maxItems && catalog.taskIDs.count == PlanPolicy.maxRemote)
        #expect(items.lazy.filter { $0.origin == .local }.count == PlanPolicy.maxItems - PlanPolicy.maxRemote)
        let leaves = remoteCount + localCount
        let excluded = Set((parents + outside).map(\.id))

        // 在生成交付索引前释放简报使用的大纲和行动快照。
        do {
            let customer = OmniCustomerScope(folderID: F.folder.id, sources: .all)
            let scope = try BriefingScope(customer: customer, catalog: catalog, items: items,
                                          preferences: .init(), now: F.now)
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, now: F.now)
            let briefing = try CustomerBriefing(scope: scope, snapshot: snapshot, since: F.day)
            let totals: [CustomerBriefing.Kind: Int] = [
                .completed: remoteCount, .pending: localCount, .overdue: localCount,
                .waiting: .zero, .stalled: .zero, .agenda: leaves
            ]
            for (kind, total) in totals {
                let section = try #require(briefing.sections.first { $0.kind == kind })
                let limit = kind == .agenda ? CustomerBriefing.Limits.agenda : CustomerBriefing.Limits.rows
                #expect(section.total == total && section.rows.count == min(limit, total))
                #expect(section.omitted == total - section.rows.count)
                #expect(excluded.isDisjoint(with: section.rows.map(\.id)))
                if kind == .pending || kind == .overdue || kind == .agenda {
                    #expect(section.rows.first?.id == tail.id)
                }
            }
        }

        let context = ReportContext(kind: .project, date: F.day,
            filter: .init(project: .project(F.project.id), folderID: F.folder.id, sources: .all))
        let delivery = try ProjectDelivery(context: context, catalog: catalog, items: items, now: F.now)
        #expect(delivery.parents == parents.count && delivery.records.count == leaves)
        #expect(excluded.isDisjoint(with: delivery.records.map(\.id)))
        #expect(delivery.totals.count == leaves && delivery.totals.milestones == leaves)
        #expect(delivery.totals.completed == remoteCount && delivery.totals.pending == localCount)
        #expect(delivery.totals.overdue == localCount)

        let timeline = try Timeline(delivery: delivery, project: F.project, items: items, now: F.now)
        #expect(timeline.taskCount == leaves && timeline.milestoneCount == leaves)
        #expect(timeline.eventCount == remoteCount + localCount)
        #expect(timeline.moves.total == localCount && timeline.moves.removed == localCount)
        #expect(timeline.moves.affectedTasks == localCount)
        #expect(timeline.events.count == Timeline.eventLimit && timeline.events.first?.taskID == tail.id)
        #expect(timeline.changes.count == Timeline.changeLimit && timeline.changes.first?.taskID == tail.id)
        #expect(timeline.milestones.count == Timeline.milestoneLimit && timeline.milestones.first?.id == tail.id)
        #expect(excluded.isDisjoint(with: timeline.events.compactMap(\.taskID)))
        #expect(excluded.isDisjoint(with: timeline.changes.compactMap(\.taskID)))
        #expect(excluded.isDisjoint(with: timeline.milestones.map(\.id)))
    }
}
