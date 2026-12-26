import Foundation
import IsleCore
import Testing
import UniformTypeIdentifiers
@testable import PaperIsle

@MainActor
@Suite("计划升级、跨视图排期和外部数据回归")
struct PlannerIntegrationTests {
    private let monday: Date
    private let calendar = PlanPolicy.calendar

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    private func isolated(_ run: (PlanStore, URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try run(PlanStore(home: root), root)
    }

    @Test("首次升级保留原字节，删除焦点释放名额，重新打开不覆盖备份")
    func upgrade() throws {
        try isolated { store, root in
            for title in ["一", "二", "三", "四"] {
                try store.save(PlanItem(title: title, planned: monday), replacing: nil)
            }
            let all = store.items
            let old = try Data(contentsOf: root.appendingPathComponent(PlanArchivePolicy.file))
            let backup = root.appendingPathComponent(PlanUpgradeBackup.file)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            for item in all.prefix(3) { _ = try store.toggleWeeklyFocus(item.id, weekStart: monday) }
            #expect(try Data(contentsOf: backup) == old)
            let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            try store.remove(try #require(all.first))
            let disk = PlanStore(home: root)
            _ = try disk.toggleWeeklyFocus(try #require(all.last).id, weekStart: monday)
            let focus = WeekFocusModel.resolved(for: monday, preferences: disk.preferences, items: disk.items)
            #expect(focus.count == 3)
            #expect(try Data(contentsOf: backup) == old)
        }
    }

    @Test("备份目录冲突停止升级，修复后可重试")
    func blockedUpgrade() throws {
        try isolated { store, root in
            try store.save(PlanItem(title: "旧任务", planned: monday), replacing: nil)
            let current = root.appendingPathComponent(PlanArchivePolicy.file)
            let old = try Data(contentsOf: current)
            let backup = root.appendingPathComponent(PlanUpgradeBackup.file)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            let item = try #require(store.items.first)
            #expect(throws: Problem.self) { _ = try store.toggleWeeklyFocus(item.id, weekStart: monday) }
            #expect(try Data(contentsOf: current) == old)
            try FileManager.default.removeItem(at: backup)
            _ = try store.toggleWeeklyFocus(item.id, weekStart: monday)
            #expect(try Data(contentsOf: backup) == old)
        }
    }

    @Test("自然语言排期在本机和远端保留时长，取消日期清除时刻，回读逐项匹配")
    func schedule() throws {
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:], tags: [],
                                  plannedDates: [:], displayOnly: [])
        let request = PlanCreationRequest(version: UUID(), day: monday)
        var row = try InlineTaskDraft.prepare(request, items: [], preferences: .init(), catalog: catalog,
                                              enabled: true, pending: false)
        let title = "整理资料 明天 30分钟"
        let match = try #require(NaturalDateParser.parse(title, referenceDate: monday))
        var form = PlanForm(PlanItem(title: title, planned: monday), choices: [])
        try form.applySchedule(match, now: monday)
        let next = try day(1)
        #expect(form.item.title == "整理资料" && form.item.planned == next && form.item.estimatedMinutes == 30)
        form.item.plannedClock = PlanClock(hour: 9, minute: 30)
        form.item.planned = nil
        form.reason = "取消排期"
        #expect(try form.checked().plannedClock == nil)
        row.title = match.cleanedTitle
        row.planned = next
        row.estimatedMinutes = match.estimatedMinutes
        #expect(try row.checkedLocal().estimatedMinutes == 30)
        try row.switchOrigin(now: monday)
        row.estimatedMinutes = match.estimatedMinutes
        let values = try row.checkedOmni().values
        #expect(values.estimatedMinutes == 30)
        var actual = values
        actual.estimatedMinutes = nil
        #expect(!actual.matches(values))
        actual = values
        actual.flagged = true
        #expect(!actual.matches(values))
    }

    @Test("跨项目拖动只更改项目，拒绝过期指令")
    func regroup() throws {
        try isolated { store, _ in
            var first = PlanItem(title: "第一项", planned: monday)
            first.project = PlanFacet(id: "first", path: ["项目甲"])
            var second = PlanItem(title: "第二项", planned: monday)
            second.project = PlanFacet(id: "second", path: ["项目乙"])
            try store.save(first, replacing: nil)
            try store.save(second, replacing: nil)
            let saved = try #require(store.items.first { $0.id == first.id })
            let action = try GanttRegroup(item: saved, key: GanttProjection.projectKey(for: second),
                                          version: store.generation, store: store, omniEnabled: false)
            try action.saveLocal(in: store)
            let moved = try #require(store.items.first { $0.id == first.id })
            #expect(moved.project == second.project && moved.planned == monday)
            #expect(throws: Problem.self) { try action.saveLocal(in: store) }
        }
    }

    @Test("重复任务的工时与时刻归到完成实例，重复同步不累加")
    func occurrences() throws {
        try isolated { store, root in
            func snapshot(_ next: Date, _ history: [String: Date]) -> OmniSnapshot {
                let records = (history.keys.sorted() + ["cycle"]).map { id in
                    OmniPlanRecord(id: id, title: "例行任务", project: nil, tags: [], planned: history[id] ?? next,
                                   due: nil, completed: history[id], status: history[id] == nil ? .open : .completed)
                }
                let states = records.map { ($0.id, OmniCatalog.CompletionState(repeating: true, past: $0.completed != nil, modified: nil)) }
                var days = history
                days["cycle"] = next
                return OmniSnapshot(items: records, catalog: OmniCatalog(folders: [], projects: [], taskIDs: records.map(\.id),
                    parents: [:], tags: [], plannedDates: days, displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
            }
            try store.mergeSnapshot(snapshot(monday, [:]), links: [])
            let old = try #require(store.items.first)
            var updated = old
            updated.plannedClock = PlanClock(hour: 9, minute: 30)
            updated.actualMinutes = 30
            try store.save(updated, replacing: old)
            let sync = snapshot(try day(1), ["cycle.0": monday])
            try store.mergeSnapshot(sync, links: [])
            try store.mergeSnapshot(sync, links: [])
            let items = PlanStore(home: root).items
            let past = try #require(items.first { $0.remoteID == "cycle.0" })
            let next = try #require(items.first { $0.remoteID == "cycle" })
            #expect(past.actualMinutes == 30 && past.plannedClock == updated.plannedClock)
            #expect(past.reviewIdentity == old.reviewIdentity)
            #expect(next.actualMinutes == nil && next.plannedClock == nil)
        }
    }

    @Test("同步前后都验证合并依赖图，成环时不写入推演日期")
    func combinedCycle() throws {
        try isolated { store, root in
            let facet = PlanFacet(id: "seq", path: ["顺序"])
            let records = ["a", "b"].map { OmniPlanRecord(id: $0, title: $0, project: facet, tags: [],
                planned: monday, due: nil, completed: nil, status: .open) }
            func snapshot(sequential: Bool) -> OmniSnapshot {
                let project = OmniCatalog.Project(id: facet.id, name: facet.fullName, folderID: nil,
                                                  status: .active, sequential: sequential)
                let meta = records.map { ($0.id, OmniCatalog.TaskMeta(availability: .available, sequential: false)) }
                let states = records.map { ($0.id, OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)) }
                let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: records.map(\.id), parents: [:],
                    tags: [], plannedDates: ["a": monday, "b": monday], displayOnly: [],
                    completionStates: Dictionary(uniqueKeysWithValues: states), taskMeta: Dictionary(uniqueKeysWithValues: meta))
                return OmniSnapshot(items: records, catalog: catalog)
            }
            try store.save(PlanItem(title: "起点", planned: monday), replacing: nil)
            try store.save(PlanItem(title: "终点", planned: monday), replacing: nil)
            try store.mergeSnapshot(snapshot(sequential: true), links: [], at: monday)
            let first = try #require(store.items.first { $0.title == "起点" })
            let last = try #require(store.items.first { $0.title == "终点" })
            let a = try #require(store.items.first { $0.remoteID == "a" })
            let b = try #require(store.items.first { $0.remoteID == "b" })
            let links = [PlanDependency(predecessorID: b.id, successorID: a.id),
                         PlanDependency(predecessorID: first.id, successorID: a.id),
                         PlanDependency(predecessorID: b.id, successorID: last.id)]
            #expect(throws: Problem.self) { try store.saveDependencies(links, version: store.generation) }
            #expect(store.dependencies.isEmpty)
            try store.mergeSnapshot(snapshot(sequential: false), links: [], at: monday)
            try store.saveDependencies(links, version: store.generation)
            try store.mergeSnapshot(snapshot(sequential: true), links: [], at: monday)
            let graph = GanttDependencyGraph(items: store.items, catalog: store.catalog, explicit: store.dependencies)
            let next = try day(1)
            let preview = graph.cascadePreview(from: first.id, newEstimatedEnd: next, items: store.items,
                                               catalog: store.catalog, settings: .init())
            #expect(preview.blocked && !preview.hasLocalSafeImpacts && preview.impacts.isEmpty)
            let move = try GanttMove(item: first, target: next, version: store.generation, store: store)
            #expect(throws: Problem.self) {
                try move.saveLocalShift(day: next, syncDue: false, durationDays: nil, reason: "验证",
                                        store: store, cascade: [(last, next)])
            }
            let disk = PlanStore(home: root)
            #expect(disk.issue == nil && disk.items.count == 4)
            #expect(disk.items.allSatisfy { $0.planned == monday })
            try disk.saveDependencies(Array(links.dropFirst()), version: disk.generation)
        }
    }

    @Test("系统日历仅保留区间内忙碌时段，重叠去重，全天不计入分钟数")
    func busy() throws {
        let range = DateInterval(start: monday, end: try day(1))
        func span(_ minutes: Int, free: Bool = false, cancelled: Bool = false,
                  declined: Bool = false, allDay: Bool = false) -> CalendarBusySpan? {
            CalendarBusyFeed.span(start: monday.addingTimeInterval(-60),
                end: monday.addingTimeInterval(TimeInterval(minutes * 60)), allDay: allDay,
                free: free, cancelled: cancelled, declined: declined, in: range)
        }
        #expect(span(30, free: true) == nil)
        #expect(span(30, cancelled: true) == nil)
        #expect(span(30, declined: true) == nil)
        #expect(span(0) == nil)
        let spans = [span(30), span(45), span(90, allDay: true)].compactMap { $0 }
        #expect(spans.first?.start == monday && spans.first?.title == nil)
        #expect(CalendarBusyEngine.meetingMinutes(on: monday, spans: spans) == 45)
        #expect(DayTimelineLayout.snappedMinute(forY: 60, hourHeight: 60, step: 0) == 0)
        let huge = DayTimelineLayout.snappedDuration(deltaY: .greatestFiniteMagnitude, initialMinutes: .max,
            startMinute: .min, hourHeight: .leastNormalMagnitude)
        #expect(huge == PlanClock.minutesPerDay)
    }

    @Test("甘特图导出拒绝知识库、别名和同名文件")
    func exports() throws {
        try isolated { _, root in
            let fm = FileManager.default
            let library = root.appendingPathComponent("库")
            let alias = root.appendingPathComponent("别名")
            try fm.createDirectory(at: library, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: alias, withDestinationURL: library)
            for type in [UTType.png, .pdf] {
                let name = "甘特." + (try #require(type.preferredFilenameExtension))
                let data = Data(name.utf8)
                for parent in [library, alias] {
                    let file = parent.appendingPathComponent(name)
                    #expect(throws: Problem.self) { try MarkdownExport.write(data, as: type, to: file, excluding: [library]) }
                    #expect(!fm.fileExists(atPath: file.path))
                }
                let dest = root.appendingPathComponent(name)
                try MarkdownExport.write(data, as: type, to: dest, excluding: [library])
                #expect(throws: Problem.self) { try MarkdownExport.write(Data([0]), as: type, to: dest, excluding: [library]) }
                #expect(try Data(contentsOf: dest) == data)
            }
        }
    }
}
