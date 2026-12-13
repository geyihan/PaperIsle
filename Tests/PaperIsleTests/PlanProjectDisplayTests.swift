import Foundation
import Testing
@testable import PaperIsle

@Suite("计划中心项目显示与筛选")
struct PlanProjectDisplayTests {
    private enum Sample {
        static let monday = "2026-12-14"
        static let north = PlanFacet(id: "north", path: ["工作", "合作组", "北园", "交付阶段"])
        static let south = PlanFacet(id: "south", path: ["工作", "合作组", "南园", "交付阶段"])
        static let preferences = PlanPreferences(group: .project)
    }

    private func label(_ item: PlanItem, on page: PlanProjection, at date: Date) -> String? {
        PlanCalendarMark(item: item, today: date).category(.project, projectLabels: page.projectLabels)
    }

    @Test("同名项目默认带上级，切换显示方式不改变项目选择、任务、计数与报告")
    func changingDisplay() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let first = PlanItem(title: "核对清单", planned: day, project: Sample.north)
        let second = PlanItem(title: "提交说明", planned: day, project: Sample.south)
        let filter = PlanFilter(focus: day, selected: [Sample.north.id])
        let tasks = [first, second]
        let baseline = try PlanProjection.make(items: tasks, preferences: Sample.preferences, filter: filter)
        #expect(label(first, on: baseline, at: day) == "北园 › 交付阶段")
        #expect(label(second, on: baseline, at: day) == "南园 › 交付阶段")
        let report = try PlanReport.make(page: baseline, filter: filter, group: .project)
        #expect(report.body.contains(Sample.north.fullName) && !report.body.contains(second.title))
        let expected: [PlanProjectDisplay: String] = [
            .automatic: "北园 › 交付阶段", .project: "交付阶段", .folder: "北园",
            .lastThree: "合作组 › 北园 › 交付阶段", .full: Sample.north.fullName
        ]
        for mode in PlanProjectDisplay.allCases {
            let page = try PlanProjection.make(items: tasks, preferences: Sample.preferences, filter: filter,
                                               projectDisplay: mode)
            #expect(page.selected == filter.selected && page.rows == [first])
            #expect(page.count == 2 && page.stats == baseline.stats)
            #expect(page.buckets.map(\.id) == baseline.buckets.map(\.id))
            #expect(label(first, on: page, at: day) == expected[mode])
            for item in tasks {
                let bucket = try #require(page.buckets.first { $0.id == item.project?.id })
                #expect(bucket.count == 1 && bucket.path == item.project?.fullName)
                #expect(bucket.label == label(item, on: page, at: day))
            }
            let output = try PlanReport.make(page: page, filter: filter, group: .project)
            #expect(output.markdown == report.markdown)
        }
    }

    @Test("同一项目移动后，旧副本在前也显示现行项目筛选名")
    func movedProject() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let previous = PlanFacet(id: Sample.north.id, path: ["旧位置", Sample.north.name])
        let stale = PlanItem(title: "旧任务", origin: .omniFocus, planned: day,
                             project: previous, remoteID: "old", missing: true)
        let active = PlanItem(title: "新任务", origin: .omniFocus, planned: day,
                              project: Sample.north, remoteID: "new")
        for items in [[stale, active], [active, stale]] {
            let page = try PlanProjection.make(items: items, preferences: Sample.preferences, filter: .init(focus: day))
            let bucket = try #require(page.buckets.first)
            #expect(bucket.path == Sample.north.fullName && bucket.label == "北园 › 交付阶段")
            #expect(page.buckets.count == 1 && page.stats.missing == 1 && page.stats.total == 1)
        }
    }

    @Test("完整路径相同的项目独立筛选，编号仅用于屏幕显示")
    func identicalPaths() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let clone = PlanFacet(id: "anotherNorth", path: Sample.north.path)
        let a = PlanItem(title: "初版", planned: day, project: Sample.north)
        let b = PlanItem(title: "修订", planned: day, project: clone)
        let filter = PlanFilter(focus: day, selected: [clone.id])
        let page = try PlanProjection.make(items: [a, b], preferences: Sample.preferences, filter: filter)
        #expect(page.rows == [b] && page.stats.total == 1)
        #expect(Set(page.buckets.map(\.path)) == [clone.fullName])
        #expect(Set(page.buckets.map(\.displayPath)).count == 2)
        #expect(Set(page.buckets.map(\.label)).count == 2)
        let selected = try #require(page.buckets.first { $0.id == clone.id })
        #expect(label(b, on: page, at: day) == selected.label)
        let report = try PlanReport.make(page: page, filter: filter, group: .project)
        #expect(report.body.contains(clone.fullName) && !report.body.contains(selected.displayPath))
        #expect(!report.body.contains(clone.id))
    }

    @Test("周视图未排期子任务与上级共用项目显示，统计只计已排期项")
    func unscheduledChild() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let catalog = OmniCatalog(folders: [.init(id: "park", name: "北园", parentID: nil)],
                                  projects: [.init(id: "tour", name: "导览", folderID: "park")],
                                  taskIDs: ["parent", "child"], parents: ["child": "parent"])
        let projects = try catalog.projectFacets()
        let project = try #require(projects.first)
        let parent = PlanItem(title: "路线", origin: .omniFocus, planned: day, project: project, remoteID: "parent")
        let child = PlanItem(title: "路标", origin: .omniFocus, project: project, remoteID: "child")
        let filter = PlanFilter(focus: day, source: .omniFocus, selected: [project.id])
        let page = try PlanProjection.make(items: [child, parent], preferences: Sample.preferences,
                                           filter: filter, catalog: catalog)
        let rows = page.days.flatMap(\.outline.rows)
        #expect(rows.map(\.isContext) == [false, true])
        #expect(rows.allSatisfy { label($0.item, on: page, at: day) == project.fullName })
        #expect(page.rows == [parent] && page.buckets.first?.count == 1 && page.stats.total == 1)
    }

    @Test("本地短路径和无项目正常显示，已选项目隐藏或换周仍可取消")
    func hiddenAndEmpty() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let local = PlanItem(title: "校对", planned: day, project: try .local("手册"))
        let none = PlanItem(title: "整理", planned: day)
        let cancelled = PlanItem(title: "延期", status: .cancelled, planned: day, project: Sample.north)
        var filter = PlanFilter(focus: day, selected: [Sample.north.id])
        let items = [local, none, cancelled]
        let page = try PlanProjection.make(items: items, preferences: Sample.preferences, filter: filter)
        #expect(label(local, on: page, at: day) == "手册")
        #expect(label(none, on: page, at: day) == nil)
        #expect(page.buckets.contains { $0.id == PlanProjection.unassigned && $0.label == PlanGroup.project.unassigned })
        #expect(page.hiddenCancelled == 1 && page.rows.isEmpty)
        filter.focus = filter.interval.end
        let later = try PlanProjection.make(items: items, preferences: Sample.preferences, filter: filter,
                                            projectDisplay: .full)
        #expect(later.selected == filter.selected && later.rows.isEmpty)
        let retained = try #require(later.buckets.first { $0.id == Sample.north.id })
        #expect(retained.label == Sample.north.fullName && retained.count == .zero)
    }
}
