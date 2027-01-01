import Foundation
import IsleCore
import IslePlanning
import OSLog

// MARK: - Week Capacity Check Engine (Section 07 / C01 / C02)

enum GoalCalendarReadState: Equatable, Sendable {
    case disabled
    case ready(spans: [CalendarBusySpan])
    case incomplete(reason: String, known: [CalendarBusySpan] = [])

    init(result: CalendarBusyFeed.Result) {
        switch result.status {
        case .off: self = .disabled
        case .ready: self = .ready(spans: result.spans)
        case .partial, .denied, .missing, .interrupted:
            self = .incomplete(reason: result.status.warning ?? WeekBaselinePolicy.unavailable.message,
                               known: result.status.showsBusy ? result.spans : [])
        }
    }

    var spans: [CalendarBusySpan] {
        switch self {
        case .ready(let list), .incomplete(_, let list): list
        case .disabled: []
        }
    }

    var isIncomplete: Bool {
        if case .incomplete = self { return true }
        return false
    }
}

struct GoalActionCapacityItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let taskID: UUID
    let goalID: UUID
    let estimatedMinutes: Int?
    let alreadyScheduledInWeekMinutes: Int
    /// Only the uncovered part that still needs scheduling in this week (prevents double deduction).
    let uncoveredMinutes: Int
    let isBlocked: Bool
    let isExternal: Bool
}

struct GoalWeekCapacitySummary: Equatable, Sendable {
    let weekStart: Date
    let weekKey: String
    let mode: PlanCapacitySettings.Mode
    /// Total net available minutes across the 7 days (after meetings when calendar is ready).
    let availableMinutes: Int
    /// Total minutes already scheduled across ALL visible & filter-hidden items in this week.
    let existingScheduledMinutes: Int
    /// Available minus existing scheduled (floor 0) BEFORE adding uncovered goal actions.
    let remainingBeforeGoalActionsMinutes: Int
    /// Sum of uncovered minutes for the goal actions evaluated (already-scheduled parts NOT re-deducted).
    let uncoveredGoalActionMinutes: Int
    /// Remaining after placing uncovered goal actions (floor 0).
    let remainingAfterGoalActionsMinutes: Int
    /// Shortfall if uncovered goal actions exceed remaining capacity.
    let shortfallMinutes: Int
    let unestimatedActionTaskIDs: [UUID]
    let blockedActionTaskIDs: [UUID]
    let longestDailyRemainingMinutes: Int
    let countModeScheduledCount: Int
    let countModeCapacityLimit: Int
    let slotRecommendationsPaused: Bool
    let calendarScopeNotice: String
    let actionItems: [GoalActionCapacityItem]

    /// A resource assumption is a comparison, never another reservation.
    /// An incomplete calendar cannot establish a reliable capacity difference.
    func budgetDeficit(for budget: Int?) -> Int? {
        guard !slotRecommendationsPaused, let budget,
              GoalCyclePolicy.weeklyBudgetMinutesRange.contains(budget) else { return nil }
        return max(.zero, budget - availableMinutes)
    }
}

/// Existing timed sessions cover remaining work across the entire task. An
/// undated clock on a scheduled day only reserves capacity in its own week.
struct GoalReservationDemand {
    let estimate: Int?
    let scheduled: Int
    let gap: Int?

    init(item: PlanItem, week: GoalWeekWindow, now: Date, catalog: OmniCatalog?,
         settings: PlanCapacitySettings) throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .current
        let remainder = try PlanRemainder(item: item, now: now, calendar: calendar,
                                          catalog: catalog, settings: settings)
        estimate = remainder.estimateMinutes
        if let parts = item.scheduleParts {
            scheduled = try parts.reduce(into: 0) { minutes, part in
                let start = try part.interval(calendar: calendar).start
                if week.contains(start), start > now { minutes += part.minutes }
            }
            gap = remainder.gapMinutes
        } else if let day = item.planned, week.contains(day), item.plannedClock == nil,
                  day >= calendar.startOfDay(for: now) {
            // DayCapacityEngine already counts a date-only task's estimate.
            scheduled = remainder.estimateMinutes ?? .zero
            gap = remainder.gapMinutes.map { _ in .zero }
        } else {
            scheduled = item.planned.map { week.contains($0) } == true ? remainder.futureMinutes : .zero
            gap = remainder.gapMinutes
        }
    }
}

enum GoalCapacityEngine {

    /// Evaluates weekly capacity using the FULL unfiltered plan inventory (`allItems`)
    /// so temporary project/tag filters never free up hidden reservations (C01 / C02).
    /// Already-scheduled portions of goal actions are never deducted a second time.
    static func evaluateWeek(
        weekWindow: GoalWeekWindow,
        goalActionTaskIDs: [(taskID: UUID, goalID: UUID)],
        allItems: [PlanItem],
        catalog: OmniCatalog?,
        dependencies: [PlanDependency],
        settings: PlanCapacitySettings,
        calendarState: GoalCalendarReadState,
        now: Date
    ) throws -> GoalWeekCapacitySummary {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        try settings.validate()
        guard allItems.count <= PlanPolicy.maxItems,
              Set(allItems.map(\.id)).count == allItems.count,
              !weekWindow.isReviewWeek, weekWindow.start < weekWindow.endExclusive else {
            throw PlanPolicy.invalid
        }
        var cal = PlanPolicy.calendar
        cal.timeZone = .current
        guard GoalConfirmationStamp.matchesDeviceWeek(weekWindow, in: cal.timeZone) else {
            throw GoalConfirmationStamp.mismatchedWeek
        }
        var days = [Date]()
        days.reserveCapacity(PlanPolicy.weekDays)
        for offset in 0..<PlanPolicy.weekDays {
            if let day = cal.date(byAdding: .day, value: offset, to: weekWindow.start) {
                days.append(cal.startOfDay(for: day))
            }
        }
        let timeIndex = PlanTimeIndex(items: allItems, catalog: catalog, dependencies: dependencies)

        // Always summarize against ALL unfinished items in the workspace (filter-hidden reservations still count!).
        let summaries = DayCapacityEngine.summarize(
            days: days,
            items: allItems,
            allItems: allItems,
            catalog: catalog,
            dependencies: dependencies,
            timeIndex: timeIndex,
            settings: settings,
            busy: calendarState.spans,
            calendar: cal
        )

        var totalAvailable = 0
        var totalScheduled = 0
        var totalCountScheduled = 0
        var totalCountLimit = 0
        var longestDailyFree = 0

        for day in days {
            if let s = summaries[day] {
                totalAvailable += s.availableMinutes
                totalScheduled += s.scheduledMinutes
                totalCountScheduled += s.scheduledCount
                totalCountLimit += s.dailyCountLimit
                let dailyFree = max(0, s.availableMinutes - s.scheduledMinutes)
                if dailyFree > longestDailyFree { longestDailyFree = dailyFree }
            }
        }

        let remainingBefore = max(0, totalAvailable - totalScheduled)

        // Deduplicate goal action tasks so reopening or multi-goal links NEVER double-deduct (C01).
        let itemsByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })
        var seenTasks = Set<UUID>()
        var actionItems = [GoalActionCapacityItem]()
        var totalUncovered = 0
        var unestimated = [UUID]()
        var blocked = [UUID]()

        for pair in goalActionTaskIDs {
            guard seenTasks.insert(pair.taskID).inserted,
                  let item = itemsByID[pair.taskID],
                  !item.missing, item.isUnfinished else { continue }

            try Task.checkCancellation()
            let demand = try GoalReservationDemand(item: item, week: weekWindow, now: now,
                                                   catalog: catalog, settings: settings)
            let est = demand.estimate
            let isBlocked = timeIndex.blocked.contains(item.id)
            if isBlocked { blocked.append(item.id) }

            let alreadyInWeek = demand.scheduled
            let uncovered = demand.gap ?? .zero
            if est == nil { unestimated.append(item.id) }

            totalUncovered += uncovered
            actionItems.append(GoalActionCapacityItem(
                id: item.id,
                taskID: item.id,
                goalID: pair.goalID,
                estimatedMinutes: est,
                alreadyScheduledInWeekMinutes: alreadyInWeek,
                uncoveredMinutes: uncovered,
                isBlocked: isBlocked,
                isExternal: item.origin == .omniFocus
            ))
        }

        let remainingAfter = max(0, remainingBefore - totalUncovered)
        let shortfall = max(0, totalUncovered - remainingBefore)

        let slotPaused: Bool
        let scopeNotice: String
        switch calendarState {
        case .disabled:
            slotPaused = false
            scopeNotice = "未开启 Apple 日历读取，仅核对纸屿任务与每日容量。"
        case .ready:
            slotPaused = false
            scopeNotice = "已结合获准日历忙碌时段与当前工作范围内的全部排期核对容量。"
        case .incomplete(let reason, _):
            slotPaused = true
            scopeNotice = "日历读取不完整（\(reason)），已暂停空档推荐，仅统计已核实的占用。"
        }

        return GoalWeekCapacitySummary(
            weekStart: weekWindow.start,
            weekKey: weekWindow.weekKey,
            mode: settings.mode,
            availableMinutes: totalAvailable,
            existingScheduledMinutes: totalScheduled,
            remainingBeforeGoalActionsMinutes: remainingBefore,
            uncoveredGoalActionMinutes: totalUncovered,
            remainingAfterGoalActionsMinutes: remainingAfter,
            shortfallMinutes: shortfall,
            unestimatedActionTaskIDs: unestimated,
            blockedActionTaskIDs: blocked,
            longestDailyRemainingMinutes: longestDailyFree,
            countModeScheduledCount: totalCountScheduled,
            countModeCapacityLimit: totalCountLimit,
            slotRecommendationsPaused: slotPaused,
            calendarScopeNotice: scopeNotice,
            actionItems: actionItems
        )
    }
}

// MARK: - Segmented Supplement & Interruption Preview (Section 09 / C03 / C04)

struct GoalSupplementPlan: Equatable, Sendable {
    let taskID: UUID
    let estimateMinutes: Int?
    let spentMinutes: Int
    let futureScheduledMinutes: Int
    let gapToScheduleMinutes: Int
    let allowsSegmentedSupplement: Bool
    let notice: String
}

enum GoalExecutionHelper {

    /// Computes exact remaining minutes to supplement for a task using `PlanRemainder`.
    /// Local/Markdown tasks support segmented supplement (e.g. 120 - 20 - 60 = 40 -> after 40, gap = 0).
    /// OmniFocus external tasks strictly stay continuous and NEVER split into illegal segments (C03).
    static func supplementPlan(
        for item: PlanItem,
        now: Date,
        catalog: OmniCatalog?,
        settings: PlanCapacitySettings,
        calendar: Calendar = PlanPolicy.calendar
    ) throws -> GoalSupplementPlan {
        let remainder = try PlanRemainder(item: item, now: now, calendar: calendar, catalog: catalog, settings: settings)
        let spent = remainder.actualSeconds / PlanWorkPolicy.secondsPerMinute
        let gap = remainder.gapMinutes ?? 0
        let allowsSplit = item.origin != .omniFocus && item.localRepeat == nil && item.milestone != true
        let notice: String
        if !allowsSplit {
            notice = item.origin == .omniFocus
                ? "外部任务沿用连续排期规则，不拆分为非法分段。"
                : "重复任务或里程碑沿用整项连续排期。"
        } else if remainder.estimateMinutes == nil {
            notice = "任务未估时，需手动指定本次安排时长。"
        } else if gap == 0 {
            notice = "已有排期已覆盖剩余工作量，无需重复补排。"
        } else {
            notice = "估时 \(remainder.estimateMinutes ?? 0) 分钟，已做 \(spent) 分钟，未来已排 \(remainder.futureMinutes) 分钟，本次需补排 \(gap) 分钟。"
        }
        return GoalSupplementPlan(
            taskID: item.id,
            estimateMinutes: remainder.estimateMinutes,
            spentMinutes: spent,
            futureScheduledMinutes: remainder.futureMinutes,
            gapToScheduleMinutes: gap,
            allowsSegmentedSupplement: allowsSplit,
            notice: notice
        )
    }

    struct InterruptionOption: Identifiable, Equatable, Sendable {
        enum Kind: String, Sendable {
            case findContinuousSlot
            case moveFlexibleTask
            case keepRisk
            case moveToNextWeekCandidate
        }
        let id = UUID()
        let kind: Kind
        let title: String
        let detail: String
        let targetTaskID: UUID?
    }

    struct InterruptionPreview: Equatable, Sendable {
        let affectedCommitmentID: UUID
        let affectedTaskID: UUID
        let requiredMinutes: Int
        let remainingAvailableMinutes: Int
        let shortfallMinutes: Int
        let protectedPinnedTaskIDs: [UUID]
        let movableFlexibleTaskIDs: [UUID]
        let options: [InterruptionOption]
    }

    /// Read-only preview of a mid-week interruption (e.g. Friday meeting takes slot,
    /// leaving 30 min available for a 60 min commitment). Never mutates tasks or pinned blocks (C04).
    static func previewInterruption(
        commitment: GoalWeekCommitment,
        affectedTask: PlanItem,
        requiredMinutes: Int,
        remainingAvailableMinutes: Int,
        otherTasksInWeek: [PlanItem]
    ) -> InterruptionPreview {
        let shortfall = max(0, requiredMinutes - max(0, remainingAvailableMinutes))
        var pinnedIDs = [UUID]()
        var movableIDs = [UUID]()
        for task in otherTasksInWeek where task.id != affectedTask.id && task.isUnfinished && !task.missing {
            if task.hasSchedulePin {
                pinnedIDs.append(task.id)
            } else {
                movableIDs.append(task.id)
            }
        }
        var options = [InterruptionOption]()
        if shortfall == 0 {
            options.append(InterruptionOption(
                kind: .findContinuousSlot,
                title: "查找连续空档",
                detail: "本周剩余可用时间 \(remainingAvailableMinutes) 分钟，可尝试查找连续空档。",
                targetTaskID: affectedTask.id
            ))
        } else {
            options.append(InterruptionOption(
                kind: .findContinuousSlot,
                title: "查找连续空档（当前缺口 \(shortfall) 分钟）",
                detail: "需要 \(requiredMinutes) 分钟，本周仅余 \(remainingAvailableMinutes) 分钟，需释放空档后才能排入。",
                targetTaskID: affectedTask.id
            ))
        }
        if let firstMovable = movableIDs.first {
            options.append(InterruptionOption(
                kind: .moveFlexibleTask,
                title: "调整非固定任务腾出时段（\(movableIDs.count) 项可调）",
                detail: "固定时段任务（\(pinnedIDs.count) 项）保持锁定不受影响。",
                targetTaskID: firstMovable
            ))
        }
        options.append(InterruptionOption(
            kind: .keepRisk,
            title: "保留当前安排与风险提示",
            detail: "暂不移动任何任务，在今日收尾中单列该承诺风险。",
            targetTaskID: affectedTask.id
        ))
        options.append(InterruptionOption(
            kind: .moveToNextWeekCandidate,
            title: "转入下周候选",
            detail: "原承诺仍留在本周分母以便如实核对，下周可重新排期。",
            targetTaskID: affectedTask.id
        ))

        return InterruptionPreview(
            affectedCommitmentID: commitment.id,
            affectedTaskID: affectedTask.id,
            requiredMinutes: requiredMinutes,
            remainingAvailableMinutes: max(0, remainingAvailableMinutes),
            shortfallMinutes: shortfall,
            protectedPinnedTaskIDs: pinnedIDs,
            movableFlexibleTaskIDs: movableIDs,
            options: options
        )
    }

    /// Splits a work session's logged duration across two adjacent weeks at local
    /// Monday 00:00:00 using the exact `PlanWorkLog.seconds(in:)` calendar rule (C05).
    static func splitEffortAcrossWeeks(
        workLog: PlanWorkLog,
        priorWeek: GoalWeekWindow,
        nextWeek: GoalWeekWindow
    ) -> (priorWeekMinutes: Int, nextWeekMinutes: Int) {
        let priorSeconds = workLog.seconds(in: DateInterval(start: priorWeek.start, end: priorWeek.endExclusive))
        let nextSeconds = workLog.seconds(in: DateInterval(start: nextWeek.start, end: nextWeek.endExclusive))
        return (priorSeconds / PlanWorkPolicy.secondsPerMinute, nextSeconds / PlanWorkPolicy.secondsPerMinute)
    }
}

// MARK: - Dual-Section Weekly Confirmation Coordinator (Section 08 / B01 / B02)

struct GoalExecutionKey: Hashable, Sendable {
    let origin: GoalSourceOrigin
    let identity: UUID

    init(_ origin: GoalSourceOrigin, _ identity: UUID) {
        self.origin = origin
        self.identity = identity
    }

    init(_ item: PlanItem) {
        self.init(GoalStore.sourceOrigin(for: item.origin), item.reviewIdentity)
    }
}

/// Both writers must refer to the same civil week and preview. The captured
/// instant is not a key: elapsed minutes within a week do not invalidate it.
struct GoalConfirmationStamp: Equatable, Sendable {
    static let mismatchedWeek = Problem("设备和周期的所选周起止不一致，请切换至相同周界后重新核对。")
    let cycleID: UUID
    let window: GoalWeekWindow
    let activeStart: Date
    let zone: TimeZone
    let planRevision: UUID
    let goalRevision: UUID
    let omniEnabled: Bool
    let mounted: Set<UUID>

    static func matchesDeviceWeek(_ window: GoalWeekWindow, in zone: TimeZone) -> Bool {
        let calendar = GoalCycleCalendar.calendar(in: zone)
        guard !window.isReviewWeek,
              let interval = calendar.dateInterval(of: .weekOfYear, for: window.start),
              interval.start == window.start, interval.end == window.endExclusive else { return false }
        return GoalCycleCalendar.formatDayKey(interval.start, in: zone) == window.weekKey
    }

    @MainActor
    static func capture(cycle: GoalCycle, window: GoalWeekWindow, planStore: PlanStore,
                        goalStore: GoalStore, omniEnabled: Bool, mounted: Set<UUID>) throws -> Self {
        let now = goalStore.clock()
        let active = try ReportPeriod(unit: .week, focus: now, now: now)
        guard matchesDeviceWeek(window, in: active.calendar.timeZone) else { throw mismatchedWeek }
        guard window.start == active.start || window.start == active.end else {
            throw WeekBaselinePolicy.confirmationRange
        }
        guard planStore.issue == nil, goalStore.issue == nil,
              let live = goalStore.cycles.first(where: { $0.id == cycle.id }),
              [.active, .scheduled].contains(live.effectiveStatus(at: now)),
              try GoalCycleCalendar.windows(for: live).contains(window),
              goalStore.settlement(in: cycle.id, weekIndex: window.index) == nil else {
            throw WeekBaselinePolicy.confirmationStale
        }
        return Self(cycleID: cycle.id, window: window, activeStart: active.start, zone: active.calendar.timeZone,
                    planRevision: planStore.generation, goalRevision: goalStore.generation,
                    omniEnabled: omniEnabled, mounted: mounted)
    }

    @MainActor
    func validate(planStore: PlanStore, goalStore: GoalStore, omniEnabled: Bool, mounted: Set<UUID>) throws {
        guard let cycle = goalStore.cycles.first(where: { $0.id == cycleID }),
              try Self.capture(cycle: cycle, window: window, planStore: planStore,
                               goalStore: goalStore, omniEnabled: omniEnabled, mounted: mounted) == self else {
            throw WeekBaselinePolicy.confirmationStale
        }
        try planStore.checkRevision(planRevision)
        guard try goalStore.archive.read().revisionID == goalRevision else { throw GoalArchivePolicy.stale }
    }
}

enum GoalCandidateReason: Int, Sendable {
    case roadmap, carryover, focus, approaching, linked

    var label: String {
        switch self {
        case .roadmap: "本周规划"
        case .carryover: "上周遗留"
        case .focus: "本周重点"
        case .approaching: "临近节点"
        case .linked: "目标关联"
        }
    }
}

struct GoalCommitmentCandidate: Identifiable, Equatable, Sendable {
    let id: UUID
    let task: PlanItem
    let goalID: UUID
    let goalTitle: String
    let reasons: [String]
    let defaultCondition: GoalCommitmentCondition
    let estimatedMinutes: Int?
    let scheduledInWeekMinutes: Int
    let unscheduledRiskMinutes: Int?
}

@MainActor
enum GoalDualConfirmationCoordinator {

    /// Builds ordered, deduplicated candidates for weekly goal commitments:
    /// 1. Planned in this roadmap week
    /// 2. Carried over from previous week's unfulfilled commitments
    /// 3. Current `WeekFocusStrip` focus items (used as candidate defaults, never locked)
    /// 4. Upcoming milestone linked tasks
    /// 5. Other active goal-linked tasks (manual choice)
    static func candidates(
        cycle: GoalCycle,
        weekWindow: GoalWeekWindow,
        goalStore: GoalStore,
        planStore: PlanStore,
        omniEnabled: Bool,
        mountedLibraryIDs: Set<UUID>?
    ) throws -> [GoalCommitmentCandidate] {
        let activeGoals = goalStore.goals(in: cycle.id).filter { $0.status.acceptsNewRecommendations }
        let goalsByID = Dictionary(uniqueKeysWithValues: activeGoals.map { ($0.id, $0) })
        let byExecution = Dictionary(grouping: planStore.items, by: GoalExecutionKey.init)
        let effectiveCatalog = omniEnabled ? planStore.catalog : nil
        let workResolution = try planStore.preferences.workScope.resolve(catalog: effectiveCatalog)
        guard !workResolution.unavailable else { throw PlanWorkScope.unavailable }
        let focusIDs = Set(WeekFocusModel.resolved(for: weekWindow.start, preferences: planStore.preferences, items: planStore.items).map(\.id))

        let previous: Set<GoalExecutionKey> = {
            guard weekWindow.index > 1 else { return [] }
            let prevCommits = goalStore.commitments(in: cycle.id, weekIndex: weekWindow.index - 1)
            if let prevSettle = goalStore.settlement(in: cycle.id, weekIndex: weekWindow.index - 1) {
                return Set(prevSettle.records.filter { $0.verdict != .fulfilled }.map { GoalExecutionKey($0.origin, $0.reviewIdentity) })
            }
            return Set(prevCommits.map { GoalExecutionKey($0.origin, $0.reviewIdentity) })
        }()

        let alreadyCommitted = Set(goalStore.commitments(in: cycle.id, weekIndex: weekWindow.index)
            .map { GoalExecutionKey($0.origin, $0.reviewIdentity) })

        struct Bucket {
            let task: PlanItem
            let goalID: UUID
            let goalTitle: String
            var reasons: [String]
            var priorityRank: Int
        }
        var merged = [GoalExecutionKey: Bucket]()

        func register(task: PlanItem, goal: GoalItem, for source: GoalCandidateReason) {
            guard !task.missing, task.isUnfinished, GoalTaskAccess.allows(
                task, scope: workResolution, omniEnabled: omniEnabled, mountedLibraryIDs: mountedLibraryIDs
            ) else { return }
            let reason = source.label
            let rank = source.rawValue
            let instanceKey = GoalExecutionKey(task)
            guard !alreadyCommitted.contains(instanceKey) else { return }
            if var existing = merged[instanceKey] {
                if !existing.reasons.contains(reason) { existing.reasons.append(reason) }
                existing.priorityRank = min(existing.priorityRank, rank)
                merged[instanceKey] = existing
            } else {
                merged[instanceKey] = Bucket(task: task, goalID: goal.id, goalTitle: goal.title, reasons: [reason], priorityRank: rank)
            }
        }

        let links = goalStore.links(for: cycle.id)
        for link in links.sorted(by: { $0.isPrimaryGoal && !$1.isPrimaryGoal }) {
            let key = GoalExecutionKey(link.origin, link.reviewIdentity)
            guard let goal = goalsByID[link.goalID], let matches = byExecution[key],
                  matches.count == 1, let task = matches.first else { continue }
            if let mountedLibraryIDs, let source = link.sourceDocumentKey,
               !mountedLibraryIDs.contains(source.library) { continue }
            if link.candidateWeekIndex == weekWindow.index {
                register(task: task, goal: goal, for: .roadmap)
            }
            if previous.contains(key) {
                register(task: task, goal: goal, for: .carryover)
            }
            if focusIDs.contains(task.id) {
                register(task: task, goal: goal, for: .focus)
            }
            if let msID = link.milestoneID,
               goal.milestones.contains(where: { $0.id == msID && $0.weekIndex <= weekWindow.index + 1 && $0.verdict != .passed }) {
                register(task: task, goal: goal, for: .approaching)
            }
            register(task: task, goal: goal, for: .linked)
        }

        let now = goalStore.clock()
        return try merged.values.sorted {
            if $0.priorityRank != $1.priorityRank { return $0.priorityRank < $1.priorityRank }
            return $0.task.title.localizedStandardCompare($1.task.title) == .orderedAscending
        }.map { bucket in
            let demand = try GoalReservationDemand(item: bucket.task, week: weekWindow, now: now,
                                                   catalog: effectiveCatalog,
                                                   settings: planStore.preferences.effectiveCapacity)
            return GoalCommitmentCandidate(
                id: bucket.task.id,
                task: bucket.task,
                goalID: bucket.goalID,
                goalTitle: bucket.goalTitle,
                reasons: bucket.reasons,
                defaultCondition: .taskCompletion,
                estimatedMinutes: demand.estimate,
                scheduledInWeekMinutes: demand.scheduled,
                unscheduledRiskMinutes: demand.gap.flatMap { $0 > 0 ? $0 : nil }
            )
        }
    }

    /// Commits whole-week plan confirmation and/or weekly goal commitments independently.
    /// Already-confirmed whole-week plans are NEVER reset when submitting goal commitments (B02).
    static func commitDual(
        confirmWholeWeek: Bool,
        weekPreview: WeekPlanConfirmation?,
        confirmGoalCommitments: Bool,
        cycleID: UUID?,
        weekIndex: Int?,
        drafts: [GoalCommitmentDraftItem],
        tasks: [GoalTaskSnapshot],
        planStore: PlanStore,
        goalStore: GoalStore,
        omniEnabled: Bool,
        expectedGoalRevision: UUID?,
        previewStamp: GoalConfirmationStamp,
        mounted: Set<UUID>,
        replacing originalID: UUID? = nil,
        reason: String = ""
    ) -> GoalMultiStepReceipt {
        let opID = UUID()
        var weekConfirmedAt: Date?
        var weekStatus: GoalMultiStepReceipt.StepStatus = confirmWholeWeek ? .pending : .notSelected
        var goalStatus: GoalMultiStepReceipt.StepStatus = confirmGoalCommitments ? .pending : .notSelected
        var committedCount = 0
        var errors = [String]()

        func checkPreview() throws {
            guard cycleID == previewStamp.cycleID, weekIndex == previewStamp.window.index,
                  expectedGoalRevision == previewStamp.goalRevision else {
                throw WeekBaselinePolicy.confirmationStale
            }
            try previewStamp.validate(planStore: planStore, goalStore: goalStore,
                                      omniEnabled: omniEnabled, mounted: mounted)
        }
        if confirmWholeWeek {
            do {
                try checkPreview()
                guard let weekPreview, weekPreview.confirmedAt == nil,
                      weekPreview.start == previewStamp.window.start else {
                    throw WeekBaselinePolicy.confirmationStale
                }
                weekConfirmedAt = try planStore.confirmWeek(weekPreview, omniEnabled: omniEnabled)
                weekStatus = .succeeded
            } catch {
                weekStatus = .failedRetryable
                errors.append("整周计划确认失败：\(error.localizedDescription)")
            }
        }

        if confirmGoalCommitments {
            do {
                try checkPreview()
                guard let cycleID, let weekIndex, !drafts.isEmpty else { throw PlanPolicy.invalid }
                let current = try GoalStore.taskSnapshots(
                    from: planStore.items, preferences: planStore.preferences, catalog: planStore.catalog,
                    omniEnabled: omniEnabled, mountedLibraryIDs: mounted, weekWindow: previewStamp.window,
                    now: goalStore.clock())
                guard current == tasks else { throw WeekBaselinePolicy.confirmationStale }
                if let originalID {
                    guard drafts.count == 1, let replacement = drafts.first,
                          goalStore.commitments(in: cycleID, weekIndex: weekIndex).contains(where: {
                              $0.id == originalID && $0.status == .active && $0.countsInDenominator
                          }) else { throw WeekBaselinePolicy.confirmationStale }
                    _ = try goalStore.replaceCommitmentMidWeek(originalCommitmentID: originalID,
                        replacementDraft: replacement, reason: reason, tasks: current,
                        expectedRevision: expectedGoalRevision)
                    committedCount = 1
                } else {
                    let saved = try goalStore.confirmCommitments(
                        cycleID: cycleID, weekIndex: weekIndex, drafts: drafts, tasks: current,
                        expectedRevision: expectedGoalRevision, operationID: opID)
                    committedCount = saved.count
                }
                goalStatus = .succeeded
            } catch {
                goalStatus = .failedRetryable
                errors.append("目标承诺确认失败：\(error.localizedDescription)")
            }
        }
        GoalArchivePolicy.log.info("Weekly confirmation operation=\(opID.uuidString, privacy: .public) week=\(weekStatus.rawValue, privacy: .public) goals=\(goalStatus.rawValue, privacy: .public) count=\(committedCount)")
        return GoalMultiStepReceipt(
            id: UUID(),
            operationID: opID,
            kind: .weekDualConfirmation,
            primaryArtifactStatus: weekStatus,
            linkArtifactStatus: goalStatus,
            createdTaskIDs: [],
            savedNoteKey: nil,
            savedNoteTitle: nil,
            weekPlanConfirmedAt: weekConfirmedAt,
            goalCommitmentCount: committedCount,
            errorMessage: errors.isEmpty ? nil : errors.joined(separator: "；")
        )
    }
}
