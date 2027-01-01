import SwiftUI
import IsleCore

enum DayRoutineModel {
    static let defaultReason = "每日规划"
    static let pinned = "排期已固定，可在任务详情中调整。"
    enum CarryoverAction: String, CaseIterable, Identifiable, Sendable {
        case today = "移到今天"
        case tomorrow = "明天"
        case nextMonday = "下周一"
        case unschedule = "未排期"
        case cancel = "取消"
        case skip = "暂不处理"
        var id: Self { self }
    }

    struct MorningSuggestion: Identifiable, Equatable, Sendable {
        enum Tag: String, Sendable {
            case deferredToday = "今日解冻"
            case dueSoon = "48h 内截止"
            case flagged = "旗标"
            case goalCommitment = "本周承诺"
        }
        var id: UUID { item.id }
        let item: PlanItem
        let tags: [Tag]
    }

    struct EveningSnapshot: Equatable, Sendable {
        let day: Date
        let filter: PlanFilter
        let group: PlanGroup
        let workRestricted: Bool
        let plan: PlanStats
        let completedToday: [PlanItem]
        let completedElsewhere: [PlanItem]
        let unknownCompletions: [PlanItem]
        let remainingToday: [PlanItem]
        let effortOnly: [PlanItem]
        let effortSeconds: [UUID: Int]
        let runningIDs: Set<UUID>
        let catchUp: Int
        let early: Int
        let unscheduled: Int
        let totalEstimatedMinutes: Int
        // All-time effort for today's completed tasks, kept distinct from today's work.
        let totalCompletedSeconds: Int
        var totalActualMinutes: Int { totalCompletedSeconds / PlanWorkPolicy.secondsPerMinute }
        let estimatedCount: Int
        let recordedCount: Int

        var totalEffortSeconds: Int { effortSeconds.values.reduce(.zero, +) }
        var hasTasks: Bool { plan.hasReportRows || !completedToday.isEmpty || !effortOnly.isEmpty }
        var movable: [PlanItem] { remainingToday.filter { $0.scheduleParts == nil && !$0.hasSchedulePin } }
        func movable(to day: Date?) -> [PlanItem] {
            day == nil ? movable.filter { $0.localRepeat == nil } : movable
        }
    }

    static func nextMonday(after day: Date, calendar: Calendar = PlanPolicy.calendar) -> Date {
        let start = calendar.startOfDay(for: day)
        if let week = calendar.dateInterval(of: .weekOfYear, for: start) {
            return week.end
        }
        return calendar.date(byAdding: .day, value: 7, to: start) ?? start
    }

    static func targetDate(for action: CarryoverAction, today: Date, calendar: Calendar = PlanPolicy.calendar) -> Date? {
        let start = calendar.startOfDay(for: today)
        switch action {
        case .today: return start
        case .tomorrow: return calendar.date(byAdding: .day, value: 1, to: start)
        case .nextMonday: return nextMonday(after: start, calendar: calendar)
        case .unschedule, .cancel, .skip: return nil
        }
    }

    static func inScopeItems(
        _ snapshot: [PlanItem],
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter
    ) throws -> (items: [PlanItem], schedules: OmniPlanSchedules) {
        let selected = try filter.validatedSelection(preferences: preferences)
        let work = try preferences.workScope.resolve(catalog: catalog)
        let customer = try filter.customerResolution(in: catalog, work: work)
        var tagParents = [String: String]()
        if preferences.group == .tag, !selected.isEmpty, !preferences.collapsed.isEmpty {
            tagParents = try PlanTagTree.scoped(snapshot, catalog: catalog, customer: customer, work: work).parent
        }
        let schedules: OmniPlanSchedules
        if let catalog {
            schedules = try OmniPlanSchedules(validated: catalog, items: snapshot)
        } else {
            schedules = .init()
        }
        let scoped = snapshot.filter { item in
            guard !item.missing,
                  work.includes(item),
                  customer?.includes(item) ?? true,
                  filter.source == nil || filter.source == item.origin else { return false }
            return PlanProjection.matchesGroup(item, preferences: preferences, selected: selected, tagParents: tagParents)
        }
        return (scoped, schedules)
    }

    static func visibleForReport(_ item: PlanItem, referenceDay: Date, time: PlanTimeIndex?,
                                 catalog: OmniCatalog?, calendar: Calendar = PlanPolicy.calendar) -> Bool {
        guard !item.missing, item.status.countsAsWork else { return false }
        guard item.isUnfinished, let time else { return true }
        return PlanTimeModel.availability(for: item, referenceDay: referenceDay, catalog: catalog,
                                           projectStatuses: time.statuses, blockedByDependency: time.blocked,
                                           calendar: calendar).isAvailable
    }

    struct MorningSnapshot {
        var carryover = [PlanItem]()
        var suggestions = [MorningSuggestion]()
        var existing = [PlanItem]()
        var hierarchy = PlannerListHierarchy.empty
        var visibleGoals = Set<UUID>()

        /// Counts, capacity, the local commit and the optional OmniFocus preview
        /// all consume this same, re-projected set of actions.
        func selectedUpdates(pickedIDs: Set<UUID>, carryoverActions: [UUID: CarryoverAction],
                             today: Date, reason: String) -> [(before: PlanItem, after: PlanItem, reason: String)] {
            let start = PlanPolicy.calendar.startOfDay(for: today)
            let explanation = reason.clean.isEmpty ? DayRoutineModel.defaultReason : reason.clean
            var updates = [(PlanItem, PlanItem, String)]()
            var seen = Set<UUID>()
            for item in carryover where item.scheduleParts == nil && !item.hasSchedulePin {
                guard let action = carryoverActions[item.id], action != .skip,
                      seen.insert(item.id).inserted else { continue }
                var next = item
                switch action {
                case .today, .tomorrow, .nextMonday:
                    guard let day = DayRoutineModel.targetDate(for: action, today: start),
                          !PlanDeadline.conflicts(day: day, due: item.due) else { continue }
                    next.planned = day
                case .unschedule:
                    guard item.localRepeat == nil else { continue }
                    next.planned = nil
                    next.plannedClock = nil
                case .cancel:
                    guard item.origin != .omniFocus else { continue }
                    next.status = .cancelled
                    next.completed = nil
                case .skip:
                    continue
                }
                updates.append((item, next, explanation))
            }
            for suggestion in suggestions where pickedIDs.contains(suggestion.id) {
                let item = suggestion.item
                guard !item.hasSchedulePin, item.scheduleParts == nil,
                      !PlanDeadline.conflicts(day: start, due: item.due),
                      seen.insert(item.id).inserted else { continue }
                var next = item
                next.planned = start
                updates.append((item, next, explanation))
            }
            return updates
        }
    }

    /// A split's planned date is a mirror of its first part. Use only the
    /// archived civil dates for these summaries, even after a time zone change.
    private static func splitSchedule(_ item: PlanItem, during range: Range<Date>,
                                      calendar: Calendar) throws -> (minutes: Int, last: Date)? {
        guard let parts = item.scheduleParts else { return nil }
        try item.validateStoredParts()
        var minutes = Int.zero
        var last: Date?
        for part in parts {
            guard let day = part.displayDay(in: calendar) else { throw PlanPolicy.invalid }
            if range.contains(day) { minutes += part.minutes }
            last = day
        }
        guard let last else { throw PlanPolicy.invalid }
        return (minutes, last)
    }

    /// Build the work scope and inherited calendar only once for the whole sheet.
    static func morning(in snapshot: [PlanItem], today: Date, catalog: OmniCatalog?,
                        preferences: PlanPreferences, filter: PlanFilter,
                        calendar: Calendar = PlanPolicy.calendar, timeline: Bool = false,
                        includeHierarchy: Bool = false, dependencies: [PlanDependency] = [],
                        goalIdentities: Set<UUID> = []) throws -> MorningSnapshot {
        let (scoped, schedules) = try inScopeItems(snapshot, catalog: catalog, preferences: preferences, filter: filter)
        let start = calendar.startOfDay(for: today)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        let horizon = calendar.date(byAdding: .hour, value: 48, to: start) ?? start
        var result = MorningSnapshot()
        let hideUnavailable = filter.hideUnavailable && filter.scope != .review
        let time = hideUnavailable
            ? PlanTimeIndex(items: snapshot, catalog: catalog, dependencies: dependencies) : nil
        let visible = hideUnavailable || includeHierarchy ? scoped.filter {
            visibleForReport($0, referenceDay: start, time: time, catalog: catalog, calendar: calendar)
        } : []
        if includeHierarchy {
            // Both steps share the same scope. An unscheduled parent supplies
            // context without taking a slot in the selection or capacity.
            result.hierarchy = try PlannerListHierarchy(items: visible, catalog: catalog)
        }
        let visibleIDs = hideUnavailable ? Set(visible.map(\.id)) : nil
        for item in scoped where item.status == .todo || item.status == .doing {
            let isVisible = visibleIDs?.contains(item.id) ?? true
            let committed = isVisible && goalIdentities.contains(item.reviewIdentity)
            if committed { result.visibleGoals.insert(item.reviewIdentity) }
            if let split = try splitSchedule(item, during: start..<end, calendar: calendar) {
                // A past first part does not make the whole task overdue.
                // Keep the remaining reservations out of whole-task scheduling.
                if split.minutes > .zero {
                    result.existing.append(item)
                } else if split.last < start, isVisible {
                    result.carryover.append(item)
                }
                continue
            }
            if let planned = item.planned, planned < end {
                if planned >= start { result.existing.append(item); continue }
                if isVisible { result.carryover.append(item) }
                // The timeline's urgent list remains independent. Only the
                // two-step morning sheet must prevent duplicate decisions.
                if !timeline { continue }
            }
            guard isVisible else { continue }
            if item.hasSchedulePin && !timeline { continue }
            if item.planned == nil, schedules[item] != nil { continue }
            var tags = [MorningSuggestion.Tag]()
            if let deferred = PlanTimeModel.deferDate(for: item, catalog: catalog),
               deferred >= start && deferred < end { tags.append(.deferredToday) }
            if let due = item.due, due >= start && due <= horizon { tags.append(.dueSoon) }
            if PlanTimeModel.isFlagged(item, catalog: catalog) { tags.append(.flagged) }
            if committed, item.planned == nil, !item.hasSchedulePin {
                tags.append(.goalCommitment)
            }
            if !tags.isEmpty { result.suggestions.append(.init(item: item, tags: tags)) }
        }
        result.carryover.sort { ($0.planned ?? .distantPast) < ($1.planned ?? .distantPast) }
        result.suggestions.sort { ($0.item.due ?? .distantFuture) < ($1.item.due ?? .distantFuture) }
        return result
    }

    static func carryover(in snapshot: [PlanItem], today: Date, catalog: OmniCatalog?,
                          preferences: PlanPreferences, filter: PlanFilter,
                          calendar: Calendar = PlanPolicy.calendar) throws -> [PlanItem] {
        try morning(in: snapshot, today: today, catalog: catalog, preferences: preferences,
                    filter: filter, calendar: calendar).carryover
    }

    /// Tasks not yet planned for today that thaw today (deferDate), are due within 48h, or are flagged.
    static func morningSuggestions(
        in snapshot: [PlanItem],
        today: Date,
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter,
        calendar: Calendar = PlanPolicy.calendar
    ) throws -> [MorningSuggestion] {
        try morning(in: snapshot, today: today, catalog: catalog, preferences: preferences,
                    filter: filter, calendar: calendar).suggestions
    }

    static func eveningSummary(
        in snapshot: [PlanItem],
        today: Date,
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter,
        calendar: Calendar = PlanPolicy.calendar,
        dependencies: [PlanDependency] = [],
        now: Date = .now
    ) throws -> EveningSnapshot {
        try eveningList(in: snapshot, today: today, catalog: catalog, preferences: preferences,
                        filter: filter, calendar: calendar, dependencies: dependencies,
                        now: now, includeHierarchy: false).summary
    }

    struct EveningList {
        let summary: EveningSnapshot
        let hierarchy: PlannerListHierarchy
    }

    static func eveningList(
        in snapshot: [PlanItem],
        today: Date,
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter,
        calendar: Calendar = PlanPolicy.calendar,
        dependencies: [PlanDependency] = [],
        now: Date = .now,
        includeHierarchy: Bool = true
    ) throws -> EveningList {
        try PlanPolicy.validateDate(today)
        try PlanPolicy.validateDate(now)
        guard snapshot.count <= PlanPolicy.maxItems, dependencies.count <= PlanPolicy.maxDependencies,
              let day = calendar.dateInterval(of: .day, for: today), day.end > day.start else {
            throw PlanPolicy.invalid
        }
        // Never let a formerly selected, now hidden tag silently broaden an export.
        guard preferences.group != .tag || preferences.hidden.isDisjoint(with: filter.selected) else {
            throw PlanReport.Format.stale
        }
        // The same remote task may have historical occurrences. Their review
        // identities must be unique before date or source filters hide a collision.
        try WeekIdentities.validate(snapshot)
        guard Set(snapshot.lazy.map(\.id)).count == snapshot.count else { throw PlanArchivePolicy.invalidSync }
        try PlanWorkLog.validate(snapshot)
        let (scoped, _) = try inScopeItems(snapshot, catalog: catalog, preferences: preferences, filter: filter)
        let time = filter.hideUnavailable && filter.scope != .review
            ? PlanTimeIndex(items: snapshot, catalog: catalog, dependencies: dependencies) : nil
        let range = day.start..<day.end
        let currentDay = range.contains(now)
        let settings = preferences.effectiveCapacity
        var runningIDs = Set<UUID>()
        var planned = [PlanItem](), completed = [PlanItem](), remaining = [PlanItem]()
        var visible = [PlanItem]()
        var unknown = [PlanItem](), elsewhere = [PlanItem]()
        var effortOnly = [PlanItem](), effortSeconds = [UUID: Int]()
        var estimated = 0, recorded = 0, estimatedCount = 0, recordedCount = 0
        var catchUp = 0, early = 0, unscheduled = 0

        // Planned progress follows the current schedule. The completion ledger
        // follows the timestamp only, so a late finish belongs to one day.
        for item in scoped {
            guard visibleForReport(item, referenceDay: day.start, time: time, catalog: catalog, calendar: calendar)
            else { continue }
            if includeHierarchy { visible.append(item) }
            let split = try splitSchedule(item, during: range, calendar: calendar)
            let scheduled = split.map { $0.minutes > .zero } ?? (item.planned.map(range.contains) == true)
            let finished = item.status == .done && item.completed.map(range.contains) == true
            // Attribute execution independently of scheduling and completion.
            // A task with work only must still produce a personal report.
            if let seconds = item.workLog?.seconds(in: day), seconds > .zero {
                effortSeconds[item.id] = seconds
                if !scheduled && !finished { effortOnly.append(item) }
            }
            // Outside today's report only that day's recorded effort can infer
            // progress. A later reservation or undated total is not evidence.
            if item.isUnfinished && (scheduled || effortSeconds[item.id] != nil) {
                let running = currentDay
                    ? PlanExecution(item, at: now, catalog: catalog, settings: settings).status == .doing
                    : item.status == .doing || effortSeconds[item.id] != nil
                if running { runningIDs.insert(item.id) }
            }
            guard scheduled || finished else { continue }
            if scheduled {
                planned.append(item)
                let estimate = split?.minutes ?? PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
                if !item.extra, let minutes = estimate {
                    guard PlanCapacitySettings.estimatedRange.contains(minutes) else { throw PlanPolicy.invalid }
                    estimated += minutes
                    estimatedCount += 1
                }
            }
            if finished {
                completed.append(item)
                if !scheduled {
                    if let date = split?.last ?? item.planned {
                        if date < day.start { catchUp += 1 }
                        if date >= day.end { early += 1 }
                    } else { unscheduled += 1 }
                }
                let actual = item.actualSeconds
                if actual > .zero {
                    recorded += actual
                    recordedCount += 1
                }
            } else if item.isUnfinished {
                remaining.append(item)
            } else if item.completed == nil {
                unknown.append(item)
            } else {
                elsewhere.append(item)
            }
        }
        let summary = EveningSnapshot(
            day: day.start, filter: filter, group: preferences.group, workRestricted: preferences.workScope.active,
            plan: PlanStats(planned, runningIDs: runningIDs), completedToday: completed, completedElsewhere: elsewhere,
            unknownCompletions: unknown, remainingToday: remaining, effortOnly: effortOnly, effortSeconds: effortSeconds,
            runningIDs: runningIDs,
            catchUp: catchUp, early: early,
            unscheduled: unscheduled, totalEstimatedMinutes: estimated, totalCompletedSeconds: recorded,
            estimatedCount: estimatedCount, recordedCount: recordedCount
        )
        let hierarchy = includeHierarchy ? try PlannerListHierarchy(items: visible, catalog: catalog) : .empty
        return EveningList(summary: summary, hierarchy: hierarchy)
    }
}

struct DayMorningSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject private var goals: GoalStore
    @ObservedObject var store: PlanStore
    let today: Date
    let filter: PlanFilter
    private var catalog: OmniCatalog? { model.omniEnabled ? store.catalog : nil }
    @UIState private var batch: OmniBatch?
    let busy: [CalendarBusySpan]
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var step = 1
    @UIState private var carryoverActions = [UUID: DayRoutineModel.CarryoverAction]()
    @UIState private var pickedIDs = Set<UUID>()
    @UIState private var reason = DayRoutineModel.defaultReason
    @UIState private var error: String?

    init(model: Workspace, store: PlanStore, today: Date, filter: PlanFilter, busy: [CalendarBusySpan],
         finish: @escaping (String) -> Void) {
        self.model = model
        self.store = store
        goals = model.goals
        self.today = today
        self.filter = filter
        self.busy = busy
        self.finish = finish
    }

    private var commitments: [GoalDayRow] {
        GoalDayRow.current(model: model, store: store, today: today, goals: goals).filter(\.needsTime)
    }

    private func snapshot(includeHierarchy: Bool, rows: [GoalDayRow]) -> DayRoutineModel.MorningSnapshot {
        let identities = Set(rows.map(\.item.reviewIdentity))
        return (try? DayRoutineModel.morning(in: store.items, today: today, catalog: catalog,
            preferences: store.preferences, filter: filter, includeHierarchy: includeHierarchy,
            dependencies: store.dependencies, goalIdentities: identities)) ?? .init()
    }

    private func projectedCapacity(_ data: DayRoutineModel.MorningSnapshot) -> DayCapacitySummary {
        let dayStart = PlanPolicy.calendar.startOfDay(for: today)
        let simulated = data.existing + selectedChanges(in: data).compactMap { change -> PlanItem? in
            let next = change.after
            return next.planned == dayStart && next.isUnfinished ? next : nil
        }
        return DayCapacityEngine.summarize(
            days: [dayStart], items: simulated, allItems: store.items,
            catalog: catalog, dependencies: store.dependencies,
            settings: store.preferences.effectiveCapacity, busy: busy
        )[dayStart] ?? DayCapacitySummary(
            date: dayStart, mode: store.preferences.effectiveCapacity.mode,
            dailyWorkMinutes: store.preferences.effectiveCapacity.dailyWorkMinutes,
            meetingMinutes: 0, availableMinutes: store.preferences.effectiveCapacity.dailyWorkMinutes,
            scheduledMinutes: 0, unestimatedCount: 0, scheduledCount: 0,
            dailyCountLimit: store.preferences.effectiveCapacity.dailyCountLimit
        )
    }

    var body: some View {
        let rows = commitments
        let data = snapshot(includeHierarchy: true, rows: rows)
        let carryover = data.carryover
        let changeCount = selectedChanges(in: data).count
        let suggestions = data.suggestions.filter { !$0.tags.contains(.goalCommitment) }
        let candidates = rows.filter { data.visibleGoals.contains($0.item.reviewIdentity) }
        let candidateTags = Dictionary(data.suggestions.filter { $0.tags.contains(.goalCommitment) }
            .map { ($0.id, $0.tags) }, uniquingKeysWith: { first, _ in first })
        VStack(spacing: .zero) {
            HStack {
                Label("每日早规划", systemImage: "sunrise").font(.title3.weight(.semibold))
                Spacer()
                Picker("步骤", selection: $step) {
                    Text("1. 清理昨日遗留 (\(carryover.count))").tag(1)
                    Text("2. 今日聚焦与排期 (\(suggestions.count + candidates.count))").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(PlannerLayout.margin)
            Divider()

            HStack(spacing: .zero) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                        if step == 1 {
                            carryoverSection(carryover, hierarchy: data.hierarchy)
                        } else {
                            if PlanPolicy.calendar.isDateInToday(today) {
                                DailyFocusPanel(model: model, store: store, scope: .morning(filter))
                            }
                            GoalDayCommitments(model: model, store: store, goals: goals, rows: candidates,
                                               tags: candidateTags, picked: pickedIDs) { item in
                                if !pickedIDs.insert(item.id).inserted { pickedIDs.remove(item.id) }
                                error = nil
                            }
                            if !suggestions.isEmpty || candidates.isEmpty {
                                suggestionsSection(suggestions, hierarchy: data.hierarchy)
                            }
                        }
                    }
                    .padding(PlannerLayout.margin)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.paper)

                Divider()
                capacitySidebar(data)
            }

            Divider()
            HStack(spacing: MistLayout.interval) {
                TextField("改期原因", text: $reason)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text("未排期和取消仅适用于本机。")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if step == 1 && (!suggestions.isEmpty || !candidates.isEmpty) {
                    Button("下一步") { step = 2 }
                }
                if model.omniEnabled {
                    Button("写回预览…", action: preview)
                        .disabled(changeCount == .zero || model.omniRefresh.requiresRefresh)
                }
                Button("仅本机应用", action: applyChanges)
                    .mistPrimaryAction()
                    .disabled(changeCount == 0)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: 54)
        }
        .frame(width: 780, height: 520)
        .mistSheet().foregroundStyle(Ink.primary)
        .onChange(of: store.generation) { _, _ in
            if batch == nil { clearInvalidSelection() }
        }
        .onChange(of: model.omniEnabled) { _, _ in clearInvalidSelection() }
        .onChange(of: model.shelves.map(\.id)) { _, _ in clearInvalidSelection() }
        .onChange(of: goals.generation) { _, _ in clearInvalidSelection() }
        .sheet(item: $batch) { draft in
            OmniBatchPreview(model: model, batch: draft, hierarchy: data.hierarchy) { outcome in
                for id in outcome.states.keys { carryoverActions[id] = nil }
                pickedIDs.subtract(outcome.states.keys)
                error = outcome.complete ? nil : OmniBatch.Policy.unknown
            }
        }
    }

    @ViewBuilder
    private func carryoverSection(_ carryover: [PlanItem], hierarchy: PlannerListHierarchy) -> some View {
        if carryover.isEmpty {
            BlankState(symbol: "checkmark.seal", title: "没有昨日未完任务", detail: "可以直接进入下一步挑选今日重点。")
        } else {
            let hasAction = carryoverActions.values.contains { $0 != .skip }
            PlannerTaskRows(carryover, hierarchy: hierarchy, item: \.self, locked: hasAction) { item in
                let action = carryoverActions[item.id] ?? .skip
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    HStack {
                        Text(verbatim: item.title).font(.headline).lineLimit(1)
                        Spacer()
                        if let planned = item.scheduleParts?.last?.displayDay(in: PlanPolicy.calendar) ?? item.planned {
                            Text("原定 \(planned.formatted(Desktop.dateFormat))")
                                .font(.caption).foregroundStyle(Ink.secondary)
                        }
                        if let due = item.due {
                            Text("截止 \(due.formatted(Desktop.dateFormat))")
                                .font(.caption)
                                .foregroundStyle(PlanDeadline.hasPassed(item, at: today) ? PlanCalendarLayout.amber : Ink.secondary)
                        }
                    }
                    if item.scheduleParts != nil {
                        Text(DayReportText.editParts).font(.caption).foregroundStyle(Ink.secondary)
                    } else if item.hasSchedulePin {
                        Text(DayRoutineModel.pinned).font(.caption).foregroundStyle(Ink.secondary)
                    } else {
                        actionButtons(for: item, action: action)
                    }
                }
                .padding(MistLayout.interval)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private func actionButtons(for item: PlanItem, action: DayRoutineModel.CarryoverAction) -> some View {
        HStack(spacing: MistLayout.compact) {
            ForEach(DayRoutineModel.CarryoverAction.allCases) { option in
                let target = DayRoutineModel.targetDate(for: option, today: today)
                let conflicts = target.map { PlanDeadline.conflicts(day: $0, due: item.due) } ?? false
                let requiresDay = option == .unschedule && item.localRepeat != nil
                let disabled = requiresDay || conflicts || (option == .cancel && item.origin == .omniFocus)
                let label = option == .cancel && item.localRepeat != nil ? LocalRepeatPolicy.cancelSeries : option.rawValue
                Button {
                    carryoverActions[item.id] = option
                    error = nil
                } label: {
                    Text(label)
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .foregroundStyle(action == option ? Ink.sheet : (disabled ? Ink.secondary.opacity(0.45) : Ink.primary))
                        .background(action == option ? Ink.accent : Ink.sheet, in: Capsule())
                        .overlay { Capsule().strokeBorder(Ink.edge, lineWidth: MistLayout.separator) }
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .help(requiresDay ? LocalRepeatPolicy.needsDate : (conflicts ? PlanDeadline.exceeded.message : label))
            }
        }
    }

    @ViewBuilder
    private func suggestionsSection(_ suggestions: [DayRoutineModel.MorningSuggestion],
                                    hierarchy: PlannerListHierarchy) -> some View {
        Text("手动排期 · 今日解冻、临近截止或旗标任务").font(.headline)
        if suggestions.isEmpty {
            BlankState(symbol: "sun.max", title: "暂无待排期项", detail: "当前范围内没有今日解冻、48 小时内截止或旗标待办。")
        } else {
            PlannerTaskRows(suggestions, hierarchy: hierarchy, item: \.item, locked: !pickedIDs.isEmpty) { suggestion in
                let item = suggestion.item
                let picked = pickedIDs.contains(item.id)
                let conflict = PlanDeadline.conflicts(day: PlanPolicy.calendar.startOfDay(for: today), due: item.due)
                Toggle(isOn: Binding(
                    get: { picked },
                    set: { value in
                        if value { pickedIDs.insert(item.id) } else { pickedIDs.remove(item.id) }
                    }
                )) {
                    HStack(spacing: MistLayout.gap) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).font(.callout.weight(.medium))
                            HStack(spacing: MistLayout.compact) {
                                ForEach(suggestion.tags, id: \.rawValue) { tag in
                                    Text(tag.rawValue).font(.caption2)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Ink.selected, in: Capsule())
                                }
                                if let est = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
                                    Text(PlanTimeModel.formatMinutes(est)).font(.caption2).foregroundStyle(Ink.accent)
                                }
                            }
                        }
                        Spacer()
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(conflict)
                .padding(MistLayout.gap)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private func capacitySidebar(_ data: DayRoutineModel.MorningSnapshot) -> some View {
        let cap = projectedCapacity(data)
        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("今日容量仪表盘").font(.headline)
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(cap.compactLabel)
                    .font(.title2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(cap.isOverloaded ? PlanCalendarLayout.amber : Ink.accent)
                GeometryReader { geo in
                    Capsule().fill(Ink.completionTrack)
                        .overlay(alignment: .leading) {
                            Capsule().fill(cap.isOverloaded ? PlanCalendarLayout.amber : Ink.accent)
                                .frame(width: geo.size.width * cap.loadFraction)
                        }
                }
                .frame(height: 6)
                Text(cap.tooltip).font(.caption).foregroundStyle(Ink.secondary)
            }
            Divider()
            Text("待提交变更：\(selectedChanges(in: data).count) 项").font(.callout.weight(.medium))
            Spacer()
        }
        .padding(PlannerLayout.margin)
        .frame(width: 220)
        .background(Ink.sheet)
    }

    private func clearInvalidSelection() {
        guard !pickedIDs.isEmpty || carryoverActions.values.contains(where: { $0 != .skip }) else { return }
        batch = nil
        pickedIDs.removeAll()
        carryoverActions.removeAll()
        error = PlanArchivePolicy.stale.message
    }

    private func selectedChanges(in data: DayRoutineModel.MorningSnapshot)
        -> [(before: PlanItem, after: PlanItem, reason: String)] {
        data.selectedUpdates(pickedIDs: pickedIDs, carryoverActions: carryoverActions, today: today, reason: reason)
    }

    private func checkedChanges() -> [(before: PlanItem, after: PlanItem, reason: String)]? {
        let updates = selectedChanges(in: snapshot(includeHierarchy: false, rows: commitments))
        let expected = carryoverActions.values.filter { $0 != .skip }.count + pickedIDs.count
        guard store.issue == nil, !updates.isEmpty, updates.count == expected else {
            error = PlanArchivePolicy.stale.message
            return nil
        }
        return updates
    }

    private func preview() {
        error = nil
        guard let updates = checkedChanges() else { return }
        let choices = updates.compactMap { update -> OmniBatch.Choice? in
            guard update.before.origin == .omniFocus, let day = update.after.planned else { return nil }
            return (update.before, day)
        }
        guard !choices.isEmpty else { error = "请选择带目标日期的 OmniFocus 任务。"; return }
        do { batch = try OmniBatch(choices: choices, filter: filter, store: store) }
        catch { self.error = error.localizedDescription }
    }

    private func applyChanges() {
        guard let updates = checkedChanges() else { return }
        do {
            try store.commitBatch(updates, version: store.generation)
            finish("已完成每日早规划，更新 \(updates.count) 项任务。")
        } catch {
            self.error = error.localizedDescription
        }
    }
}
