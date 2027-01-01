import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("共享计划派生快照")
struct PlanDerivedSnapshotTests {
    private let now = ActionFixture.now

    @Test("本机父任务截止日沿用有效截止日，子任务自身日期更晚时仍取较早日期")
    func localParentDeadline() throws {
        let parent = PlanItem(title: "上级", due: now.addingTimeInterval(86_400))
        var child = PlanItem(title: "下级", due: now.addingTimeInterval(86_400 * 3))
        child.localParentID = parent.id
        let original = [parent, child]

        let snapshot = try PlanDerivedSnapshot(items: original, catalog: nil, now: now)
        #expect(snapshot.action(for: child.id)?.effectiveDue == parent.due)
        #expect(snapshot.parent(of: child.id)?.id == parent.id)
        #expect(snapshot.children(of: parent.id).map(\.id) == [child.id])
        #expect(original == [parent, child])
    }

    @Test("OmniFocus 项目和任务元数据截止日参与有效截止日")
    func remoteEffectiveDeadline() throws {
        let row = ActionFixture.item("task")
        var catalog = ActionFixture.catalog([row])
        let projectDue = now.addingTimeInterval(86_400 * 4)
        let metadataDue = now.addingTimeInterval(86_400 * 2)
        var project = catalog.projects[0]
        project.dueDate = projectDue
        catalog = OmniCatalog(
            folders: catalog.folders, projects: [project], taskIDs: catalog.taskIDs,
            parents: catalog.parents, tags: catalog.tags, plannedDates: catalog.plannedDates,
            displayOnly: catalog.displayOnly, completionStates: catalog.completionStates,
            taskMeta: catalog.taskMeta, tagMeta: catalog.tagMeta
        )
        var metadata = catalog.taskMeta ?? [:]
        var taskMeta = metadata[row.remoteID!]
        taskMeta?.effectiveDueDate = metadataDue
        metadata[row.remoteID!] = taskMeta
        catalog.taskMeta = metadata

        let snapshot = try PlanDerivedSnapshot(items: [row], catalog: catalog, now: now)
        #expect(snapshot.action(for: row.id)?.effectiveDue == metadataDue)
    }

    @Test("依赖阻塞、项目索引、标签索引和 generation 失效均可查询")
    func indexesAndGeneration() throws {
        let first = PlanItem(title: "前置")
        var second = PlanItem(title: "后置")
        second.tags = [ActionFixture.wait]
        let generation = UUID()
        let snapshot = try PlanDerivedSnapshot(
            items: [first, second], catalog: nil,
            dependencies: [PlanDependency(predecessorID: first.id, successorID: second.id)],
            now: now, generation: generation
        )

        #expect(snapshot.action(for: second.id)?.blockedByDependency == true)
        #expect(snapshot.action(for: second.id)?.availability == .blocked)
        #expect(snapshot.tagIDs[ActionFixture.wait.id] == [second.id])
        #expect(snapshot.projectIDs.isEmpty)
        #expect(snapshot.isCurrent(generation))
        #expect(!snapshot.isCurrent(UUID()))
    }

    @Test("重复标识、父链循环和超深父链在构造阶段拒绝")
    func rejectsInvalidHierarchy() throws {
        let item = PlanItem(title: "重复")
        #expect(throws: Problem.self) {
            try PlanDerivedSnapshot(items: [item, item], catalog: nil, now: now)
        }

        var first = PlanItem(title: "一")
        var second = PlanItem(title: "二")
        first.localParentID = second.id
        second.localParentID = first.id
        #expect(throws: Problem.self) {
            try PlanDerivedSnapshot(items: [first, second], catalog: nil, now: now)
        }
    }

    @Test("大批量快照保留稳定索引并响应取消检查")
    func stableBatchConstruction() throws {
        let rows = (0..<1_000).map { PlanItem(title: "任务\($0)", planned: now) }
        let clock = ContinuousClock()
        let started = clock.now
        let snapshot = try PlanDerivedSnapshot(items: rows, catalog: nil, now: now)
        let elapsed = started.duration(to: clock.now)
        #expect(snapshot.actions.count == rows.count)
        #expect(snapshot.roots.count == rows.count)
        #expect(elapsed < .seconds(5))
    }
}

@Suite("计划视图共享派生契约与性能")
struct PlanDerivedCrossViewTests {
    private enum PerformanceBudget {
        static let counts = [5_000, 20_000]
        static let snapshotSeconds = 20
        static let viewSeconds = 30
    }

    private let now = ActionFixture.now

    private func sharedFixture() throws -> (items: [PlanItem], tag: PlanFacet, version: UUID,
                                             snapshot: PlanDerivedSnapshot) {
        let parentDue = now.addingTimeInterval(86_400)
        let childDue = now.addingTimeInterval(86_400 * 3)
        let tag = PlanFacet(id: "important", path: ["重要"])
        let parent = PlanItem(title: "父任务", planned: now, due: parentDue)
        var child = PlanItem(title: "子任务", planned: now, due: childDue)
        child.localParentID = parent.id
        child.tags = [tag]
        let items = [parent, child]
        let version = UUID()
        let snapshot = try PlanDerivedSnapshot(items: items, catalog: nil, now: now, generation: version)
        return (items, tag, version, snapshot)
    }

    @Test("同一共享快照在四象限、看板、日历和甘特图保持有效截止日与任务标识一致")
    func allViewsUseOneSemanticSnapshot() throws {
        let fixture = try sharedFixture()
        let parent = try #require(fixture.items.first)
        let child = try #require(fixture.items.last)
        let expectedDue = try #require(fixture.snapshot.action(for: child.id)?.effectiveDue)

        let config = PlanQuadrantConfig(tagIDs: [.q1: fixture.tag.id])
        let quadrants = try PlanQuadrantProjection.build(
            items: fixture.items, preferences: .init(), filter: .init(), catalog: nil,
            config: config, today: now, omniEnabled: false, now: now,
            derivedSnapshot: fixture.snapshot, generation: fixture.version
        )
        let quadrantRow = try #require(quadrants.buckets[.q1]?.first { $0.id == child.id })

        let scope = try TaskBoardScope(
            items: fixture.items, catalog: nil, version: fixture.version, enabled: false,
            now: now, derivedSnapshot: fixture.snapshot
        )
        let boardRow = try #require(scope.cards[child.reviewIdentity])

        let request = PlanRequest(
            version: fixture.version, restricted: false, filter: .init(scope: .week, focus: now),
            omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false,
            calendarRevision: UUID(), zone: .current, today: now, timeline: false,
            backlog: .unscheduled
        )
        let calendar = try PlanCalendarSnapshot(
            request: request, items: fixture.items, preferences: .init(), libraries: [:],
            catalog: nil, dependencies: [], calendar: .init(status: .off), now: now,
            derivedSnapshot: fixture.snapshot
        )
        let calendarRow = try #require(calendar.projection.rows.first { $0.id == child.id })

        let gantt = try GanttProjection.make(
            items: fixture.items, catalog: nil, preferences: .init(), filter: .init(focus: now),
            interval: DateInterval(start: now.addingTimeInterval(-86_400), end: now.addingTimeInterval(86_400 * 7)),
            now: now, generation: fixture.version, derivedSnapshot: fixture.snapshot
        )
        let ganttRow = try #require(gantt.projects.flatMap(\.rows).first { $0.id == child.id })

        #expect(quadrantRow.effectiveDue == expectedDue)
        #expect(quadrantRow.parentID == parent.id)
        #expect(boardRow.deadline == expectedDue)
        #expect(scope.parentLinks[child.reviewIdentity] == parent.reviewIdentity)
        #expect(calendarRow.id == child.id)
        #expect(calendar.projection.derived.action(for: child.id)?.effectiveDue == expectedDue)
        #expect(calendar.projection.derived.parent(of: child.id)?.id == parent.id)
        #expect(ganttRow.effectiveDue == expectedDue)
        #expect(ganttRow.depth == 1)
        #expect(quadrants.buckets.values.flatMap { $0 }.map(\.id).contains(child.id))
        #expect(scope.cards.keys.contains(child.reviewIdentity))
        #expect(calendar.projection.rows.map(\.id).contains(child.id))
        #expect(gantt.projects.flatMap(\.rows).map(\.id).contains(child.id))
    }

    @Test("过期 generation 在可写看板和甘特图入口拒绝复用")
    func rejectsStaleGeneration() throws {
        let fixture = try sharedFixture()
        let stale = UUID()
        #expect(throws: Problem.self) {
            try TaskBoardScope(items: fixture.items, catalog: nil, version: stale, enabled: false,
                               now: now, derivedSnapshot: fixture.snapshot)
        }
        #expect(throws: Problem.self) {
            try GanttProjection.make(items: fixture.items, catalog: nil, preferences: .init(),
                filter: .init(focus: now), interval: DateInterval(start: now, duration: 86_400),
                now: now, generation: stale, derivedSnapshot: fixture.snapshot)
        }
    }

    @Test("5,000 与 20,000 项任务建立共享快照并通过四视图性能门槛")
    func performanceBaselines() async throws {
        for count in PerformanceBudget.counts {
            try Task.checkCancellation()
            let items = (0..<count).map { PlanItem(title: "任务 \($0)", planned: now) }
            let version = UUID()
            let snapshotClock = ContinuousClock()
            let snapshotStart = snapshotClock.now
            let cache = PlanDerivedCache()
            let snapshot = try await cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: [],
                                                    generation: version, enabled: false, now: now)
            let snapshotElapsed = snapshotStart.duration(to: snapshotClock.now)
            let validated = try #require(snapshot)
            #expect(validated.actions.count == count)
            #expect(validated.roots.count == count)
            #expect(validated.projectIDs.isEmpty)
            #expect(validated.tagIDs.isEmpty)
            #expect(snapshotElapsed < .seconds(PerformanceBudget.snapshotSeconds))
            let hitStart = snapshotClock.now
            let hit = try await cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: [],
                                               generation: version, enabled: false, now: now)
            let hitElapsed = hitStart.duration(to: snapshotClock.now)
            #expect(hit?.generation == version)
            #expect(await cache.builds == 1)

            let boardClock = ContinuousClock()
            let boardStart = boardClock.now
            let scope = try TaskBoardScope(items: items, catalog: nil, version: version, enabled: false,
                                           now: now, derivedSnapshot: snapshot)
            _ = try TaskBoardProjection(scope: scope, state: .init())
            let boardElapsed = boardStart.duration(to: boardClock.now)
            #expect(scope.cards.count == count)
            #expect(boardElapsed < .seconds(PerformanceBudget.viewSeconds))

            let calendarClock = ContinuousClock()
            let calendarStart = calendarClock.now
            let request = PlanRequest(
                version: version, restricted: false, filter: .init(scope: .week, focus: now),
                omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false,
                calendarRevision: UUID(), zone: .current, today: now, timeline: false,
                backlog: .unscheduled
            )
            let calendar = try PlanCalendarSnapshot(
                request: request, items: items, preferences: .init(), libraries: [:], catalog: nil,
                dependencies: [], calendar: .init(status: .off), now: now,
                derivedSnapshot: snapshot
            )
            let calendarElapsed = calendarStart.duration(to: calendarClock.now)
            #expect(calendar.projection.derived.actions.count == count)
            #expect(calendar.projection.rows.count == count)
            #expect(calendarElapsed < .seconds(PerformanceBudget.viewSeconds))

            let quadrantClock = ContinuousClock()
            let quadrantStart = quadrantClock.now
            let quadrants = try PlanQuadrantProjection.build(
                items: items, preferences: .init(), filter: .init(), catalog: nil,
                config: .init(), today: now, omniEnabled: false, now: now,
                derivedSnapshot: snapshot, generation: version
            )
            let quadrantElapsed = quadrantStart.duration(to: quadrantClock.now)
            #expect(quadrants.unassigned.count == count)
            #expect(quadrantElapsed < .seconds(PerformanceBudget.viewSeconds))

            let ganttClock = ContinuousClock()
            let ganttStart = ganttClock.now
            let gantt = try GanttProjection.make(
                items: items, catalog: nil, preferences: .init(), filter: .init(focus: now),
                interval: DateInterval(start: now.addingTimeInterval(-86_400), end: now.addingTimeInterval(86_400 * 7)),
                now: now, generation: version, derivedSnapshot: snapshot
            )
            let ganttElapsed = ganttStart.duration(to: ganttClock.now)
            #expect(gantt.projects.flatMap(\.rows).count == count)
            #expect(ganttElapsed < .seconds(PerformanceBudget.viewSeconds))
            print("Plan view baseline count=\(count), snapshot=\(snapshotElapsed), hit=\(hitElapsed), board=\(boardElapsed), calendar=\(calendarElapsed), quadrant=\(quadrantElapsed), gantt=\(ganttElapsed)")
        }
    }

    private enum CacheFixture {
        static let firstTitle = "缓存任务一"
        static let secondTitle = "缓存任务二"
        static let duplicateTitle = "重复任务"
        static let storeFirstTitle = "仓库任务一"
        static let sameDayHours = 12
        static let nextDayOffset = 1
        static let project = "cache-project"
        static let missingFolder = "missing-folder"
        static let otherZoneOffset = 3_600
    }

    @Test("共享派生缓存同日命中并在日期、启用状态、代次或任务变化时失效")
    func derivedCacheHitAndInvalidation() async throws {
        let cache = PlanDerivedCache()
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .current
        let startOfDay = calendar.startOfDay(for: now)
        let sameDay = try #require(calendar.date(byAdding: .hour, value: CacheFixture.sameDayHours, to: startOfDay))
        let nextDay = try #require(calendar.date(byAdding: .day, value: CacheFixture.nextDayOffset, to: startOfDay))
        let firstItem = PlanItem(title: CacheFixture.firstTitle, planned: startOfDay)
        let secondItem = PlanItem(title: CacheFixture.secondTitle, planned: startOfDay)
        let version = UUID()

        let initial = try await cache.snapshot(
            items: [firstItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: version, enabled: false, now: startOfDay
        )
        #expect(initial?.actions.count == 1)
        #expect(await cache.builds == 1)

        let sameDayHit = try await cache.snapshot(
            items: [firstItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: version, enabled: false, now: sameDay
        )
        #expect(sameDayHit?.now == initial?.now)
        #expect(sameDayHit?.generation == version)
        #expect(await cache.builds == 1)

        let nextDayMiss = try await cache.snapshot(
            items: [firstItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: version, enabled: false, now: nextDay
        )
        #expect(nextDayMiss?.now == nextDay)
        #expect(await cache.builds == 2)

        _ = try await cache.snapshot(
            items: [firstItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: version, enabled: true, now: nextDay
        )
        #expect(await cache.builds == 3)

        let nextVersion = UUID()
        let generationMiss = try await cache.snapshot(
            items: [firstItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: nextVersion, enabled: true, now: nextDay
        )
        #expect(generationMiss?.generation == nextVersion)
        #expect(await cache.builds == 4)

        let changedTaskMiss = try await cache.snapshot(
            items: [firstItem, secondItem], catalog: nil, preferences: .init(), dependencies: [],
            generation: nextVersion, enabled: true, now: nextDay
        )
        #expect(changedTaskMiss?.actions.count == 2)
        #expect(await cache.builds == 5)
    }

    @Test("并发读取只构造一次，依赖变更和切换时区不会使用旧结果")
    func derivedConcurrentRequests() async throws {
        let cache = PlanDerivedCache(), version = UUID()
        let first = PlanItem(title: CacheFixture.firstTitle), second = PlanItem(title: CacheFixture.secondTitle)
        let items = [first, second]
        let deps = [PlanDependency(predecessorID: first.id, successorID: second.id)]
        async let a = cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: deps,
                                     generation: version, enabled: false, now: now)
        async let b = cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: deps,
                                     generation: version, enabled: false, now: now)
        let (left, right) = try await (a, b)
        #expect(left?.action(for: second.id)?.availability == .blocked)
        #expect(right?.action(for: second.id)?.availability == .blocked)
        #expect(await cache.builds == 1)

        let offset = TimeZone.current.secondsFromGMT() == .zero ? CacheFixture.otherZoneOffset : .zero
        let otherZone = try #require(TimeZone(secondsFromGMT: offset))
        await #expect(throws: Problem.self) {
            _ = try await cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: deps,
                                         generation: version, enabled: false, now: now, zone: otherZone)
        }
        let fresh = try await cache.snapshot(items: items, catalog: nil, preferences: .init(), dependencies: [],
                                             generation: version, enabled: false, now: now)
        #expect(fresh?.action(for: second.id)?.availability == .available)
        #expect(await cache.builds == 2)
    }

    @Test("同日命中不冻结任务等待时间，目录变化与工作范围失效时隔离旧信息")
    func derivedCatalogAndClock() async throws {
        let cache = PlanDerivedCache(), version = UUID()
        let id = CacheFixture.project
        let item = ActionFixture.item(id), rows = [item]
        let start = PlanPolicy.calendar.startOfDay(for: now)
        let later = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: CacheFixture.sameDayHours, to: start))
        var catalog = ActionFixture.catalog(rows)
        catalog.taskMeta?[id] = .init(deferDate: later)
        catalog.taskMeta?[id]?.effectiveDueDate = later
        for instant in [start, later] {
            let shared = try await cache.snapshot(items: rows, catalog: catalog, preferences: .init(), dependencies: [],
                                                  generation: version, enabled: true, now: instant)
            let scope = try TaskBoardScope(items: rows, catalog: catalog, version: version, enabled: true,
                                           now: instant, derivedSnapshot: shared)
            #expect(scope.cards[item.id]?.action == (instant == start ? .deferred : .ready))
            #expect(scope.cards[item.id]?.deadline == later)
        }
        #expect(await cache.builds == 1)
        catalog.taskMeta?[id]?.effectiveDueDate = nil
        let updated = try await cache.snapshot(items: rows, catalog: catalog, preferences: .init(), dependencies: [],
                                               generation: version, enabled: true, now: later)
        #expect(updated?.action(for: item.id)?.effectiveDue == nil)
        #expect(await cache.builds == 2)
        var preferences = PlanPreferences()
        preferences.workScope = .init(includedFolders: [CacheFixture.missingFolder])
        let unavailable = try await cache.snapshot(items: rows, catalog: catalog, preferences: preferences,
                                                   dependencies: [], generation: version, enabled: true, now: later)
        #expect(unavailable == nil)
        // The existing customer resolution contract rejects an unavailable
        // scope before looking at any cached hierarchy.
        do {
            _ = try PlanQuadrantProjection.build(items: rows, preferences: preferences, filter: .init(),
                catalog: catalog, config: .init(), today: later, now: later, derivedSnapshot: unavailable, generation: version)
            Issue.record("工作范围不可用时应阻止显示四象限")
        } catch let error as Problem {
            #expect(error.message == PlanWorkScope.unavailable.message)
        }
        let off = try await cache.snapshot(items: rows, catalog: catalog, preferences: .init(), dependencies: [],
                                           generation: version, enabled: false, now: later)
        let hidden = try TaskBoardScope(items: rows, catalog: catalog, version: version, enabled: false,
                                        now: later, derivedSnapshot: off)
        #expect(hidden.cards.isEmpty)
    }

    @Test("无效的重复任务会失败且不缓存")
    func derivedCacheRejectsDuplicateTask() async throws {
        let cache = PlanDerivedCache()
        let item = PlanItem(title: CacheFixture.duplicateTitle, planned: now)
        let version = UUID()
        await #expect(throws: Problem.self) {
            _ = try await cache.snapshot(
                items: [item, item], catalog: nil, preferences: .init(), dependencies: [],
                generation: version, enabled: false, now: now
            )
        }
        #expect(await cache.builds == 0)

        let valid = try await cache.snapshot(
            items: [item], catalog: nil, preferences: .init(), dependencies: [],
            generation: version, enabled: false, now: now
        )
        #expect(valid?.actions.count == 1)
        #expect(await cache.builds == 1)
    }

    @Test("已取消的读取会被拒绝且不缓存")
    func derivedCacheRejectsCancelledRead() async throws {
        let cache = PlanDerivedCache()
        let items = [PlanItem(title: CacheFixture.firstTitle, planned: now)]
        let version = UUID()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cache.snapshot(
                items: items, catalog: nil, preferences: .init(), dependencies: [],
                generation: version, enabled: false, now: now
            )
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await cache.builds == 0)
    }

    @MainActor
    @Test("PlanStore 代次切换会隔离并替换共享派生缓存")
    func storeGenerationReplacesDerivedCache() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let firstCache = store.derivedCache
        let firstGeneration = store.generation
        let before = store.items
        try store.save(PlanItem(title: CacheFixture.storeFirstTitle), replacing: nil)
        let secondCache = store.derivedCache
        let secondGeneration = store.generation
        #expect(secondGeneration != firstGeneration)
        #expect(firstCache !== secondCache)

        let firstSnapshot = try await firstCache.snapshot(
            items: before, catalog: store.catalog, preferences: store.preferences,
            dependencies: store.dependencies, generation: firstGeneration, enabled: false, now: now
        )
        #expect(firstSnapshot?.generation == firstGeneration)
        #expect(firstSnapshot?.actions.isEmpty == true)
        #expect(await firstCache.builds == 1)
        #expect(await secondCache.builds == 0)

        let secondSnapshot = try await secondCache.snapshot(
            items: store.items, catalog: store.catalog, preferences: store.preferences,
            dependencies: store.dependencies, generation: secondGeneration, enabled: false, now: now
        )
        #expect(secondSnapshot?.generation == secondGeneration)
        #expect(await firstCache.builds == 1)
        #expect(await secondCache.builds == 1)
    }
}
