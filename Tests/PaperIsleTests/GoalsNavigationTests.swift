import AppKit
import SwiftUI
import Testing
import IsleCore
import IslePlanning
@testable import PaperIsle

@MainActor
@Suite("目标导航与概览", .serialized)
struct GoalsNavigationTests {
    @Test("预约周期自动跟随执行周，手动选择跨页面保留，提前结束后回到实际结束周")
    func followsCivilWeek() throws {
        let nav = GoalsNavigationState()
        var cycle = GoalCycle(title: "写作", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", status: .scheduled)
        let weeks = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }
        let fourth = weeks[3]
        nav.select(cycle.id)
        #expect(cycle.effectiveStatus(at: fourth.start) == .active)
        #expect(nav.displayWeek(in: weeks, cycle: cycle, now: fourth.start) == 4)
        nav.selectedWeekIndex = 2
        nav.filterDomain = "写作"
        nav.activeTab = .review
        #expect(nav.displayWeek(in: weeks, cycle: cycle, now: weeks[4].start) == 2)
        let west = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let monday = try GoalsNavigationState.gridMonday(for: fourth.start, cycle: cycle, zone: west)
        #expect(GoalCycleCalendar.formatDayKey(monday, in: west) == fourth.weekKey)
        nav.openFromCalendar(cycleID: cycle.id, week: fourth.index)
        #expect(nav.selectedWeekIndex == fourth.index)
        #expect(nav.activeTab == .review)
        #expect(nav.filterDomain == "写作")
        nav.select(cycle.id, tab: .history)
        #expect(nav.filterDomain == nil)
        #expect(nav.displayWeek(in: weeks, cycle: cycle, now: weeks[4].start) == 5)
        cycle.endedEarlyAt = fourth.endExclusive
        #expect(nav.displayWeek(in: weeks, cycle: cycle, now: weeks[6].start) == 4)
        #expect(cycle.effectiveStatus(at: weeks[6].start) == .pendingReview)
    }

    @Test("窄窗口挂载历史周期入口等待异步加载完成，展示自然尺寸且不改写归档")
    func narrowWorkspace() async throws {
        enum Timing {
            static let loadTimeout: Duration = .seconds(5)
            static let pollInterval: Duration = .milliseconds(10)
        }
        try await WorkspaceTestStartup.run { files in
            let local = LocalState(examples: false)
            try local.save(to: files.settings)
            let store = GoalStore(home: files.home)
            let draft = try store.createTwelveWeekTemplateDraft()
            let cycle = try store.activateCycle(draft.cycle.id)
            return (cycle.id, store.generation)
        } operation: { model, identity in
            let store = model.goals
            let cycle = try #require(store.activeCycle)
            #expect(cycle.id == identity.0)
            let beforeMount = GoalStore(home: store.home)
            #expect(beforeMount.activeCycle?.id == identity.0)
            #expect(beforeMount.generation == identity.1)
            let size = NSSize(width: Desktop.minSize.width - Desktop.sidebarWidth, height: Desktop.minSize.height)
            let host = NSHostingView(rootView: ProjectPeriodHistoryButton(
                home: store.home, projectID: nil, items: [], onSelect: nil))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Timing.loadTimeout)
            var fittingSize = host.fittingSize
            while fittingSize.width <= 0 || fittingSize.height <= 0 {
                guard clock.now < deadline else { break }
                try await clock.sleep(for: Timing.pollInterval)
                host.layoutSubtreeIfNeeded()
                fittingSize = host.fittingSize
            }
            #expect(!window.isVisible)
            #expect(fittingSize.width > 0)
            #expect(fittingSize.height > 0)
            #expect(fittingSize.width <= size.width)
            let projection = ProjectPeriodHistory.project(
                document: store.document, projectID: nil, items: [], targetTimeZone: .current)
            #expect(projection.cycles.contains { $0.id == identity.0 })
            let afterMount = GoalStore(home: store.home)
            #expect(afterMount.activeCycle?.id == identity.0)
            #expect(afterMount.generation == identity.1)
        }
    }

    @Test("接近任务上限时，概览刷新可取消，最新范围核对实际承诺与结算")
    func productionOverviewRefresh() async throws {
        try await WorkspaceTestStartup.run { files in
            let local = LocalState(examples: false)
            try local.save(to: files.settings)
        } operation: { model, _ in
            let store = model.goals
            let plans = model.plans
            let cycle = GoalCycle(title: "概览", startWeekKey: "2027-01-04", status: .active)
            let week = try GoalCycleCalendar.windows(for: cycle)[0]
            let goal = GoalItem(cycleID: cycle.id, title: "写作", domain: "写作", expectedOutcome: "一篇",
                                acceptanceCriteria: "已复核", targetWeek: cycle.executionWeeks,
                                primaryMetric: GoalMetric(name: "成果", kind: .count, unit: "篇", targetCount: 1))
            let items = (1..<PlanPolicy.maxItems).map { PlanItem(title: "合成任务\($0)") }
            let target = items[0]
            let entry = GoalWeekCommitment(cycleID: cycle.id, weekIndex: week.index, weekKey: week.weekKey,
                goalID: goal.id, goalVersion: goal.version, taskID: target.id, reviewIdentity: target.reviewIdentity,
                origin: .local, confirmedAt: week.start, effectiveStart: week.start,
                effectiveEnd: week.endExclusive, cycleTimeZoneID: cycle.timeZoneID)
            let settlement = try GoalSettlementEngine.createSettlement(cycle: cycle, weekIndex: week.index,
                commitments: [entry], tasks: [GoalTaskSnapshot(id: target.id)], settledAt: week.endExclusive)
            let doc = GoalArchiveDocument(cycles: [cycle], goals: [goal], commitments: [entry], settlements: [settlement])
            let input = GoalWeekReadout.Key(model: model, store: plans, goalStore: store, cycle: cycle, week: week)
            let old = GoalOverviewSnapshot.Key(week: input, domain: nil, clockRevision: UUID())
            let latest = GoalOverviewSnapshot.Key(week: input, domain: goal.domain, clockRevision: old.clockRevision)
            let prefs = plans.preferences
            let superseded = Task {
                try await GoalOverviewSnapshot.load(key: old, cycle: cycle, document: doc, items: items,
                    preferences: prefs, catalog: nil, now: week.endExclusive)
            }
            superseded.cancel()
            do {
                _ = try await superseded.value
                Issue.record("取消后的旧请求返回了结果")
            } catch is CancellationError {}
            let start = ContinuousClock.now
            let result = try await GoalOverviewSnapshot.load(key: latest, cycle: cycle, document: doc, items: items,
                preferences: prefs, catalog: nil, now: week.endExclusive)
            let elapsed = start.duration(to: .now)
            print("Goal overview D10 tasks=\(items.count), commitments=1, settlements=1, elapsed=\(elapsed)")
            #expect(result.key == latest && result.key != old)
            #expect(result.readout.summary.isSettled)
            #expect(result.readout.summary.items.count == 1)
            #expect(result.readout.task(for: entry)?.id == target.id)
        }
    }
}
