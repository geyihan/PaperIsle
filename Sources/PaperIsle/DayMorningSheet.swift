import SwiftUI
import IsleCore

enum DayRoutineModel {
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
        }
        var id: UUID { item.id }
        let item: PlanItem
        let tags: [Tag]
    }

    struct EveningSnapshot: Equatable, Sendable {
        let completedToday: [PlanItem]
        let remainingToday: [PlanItem]
        let totalEstimatedMinutes: Int
        let totalActualMinutes: Int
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

    private static func inScopeItems(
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

    /// Yesterday and earlier unfinished independent tasks strictly within current workScope & customer filter.
    static func carryover(
        in snapshot: [PlanItem],
        today: Date,
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter,
        calendar: Calendar = PlanPolicy.calendar
    ) throws -> [PlanItem] {
        let (scoped, _) = try inScopeItems(snapshot, catalog: catalog, preferences: preferences, filter: filter)
        let todayStart = calendar.startOfDay(for: today)
        return scoped
            .filter { item in
                guard item.status == .todo || item.status == .doing, let planned = item.planned else { return false }
                return calendar.startOfDay(for: planned) < todayStart
            }
            .sorted { ($0.planned ?? .distantPast) < ($1.planned ?? .distantPast) }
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
        let (scoped, schedules) = try inScopeItems(snapshot, catalog: catalog, preferences: preferences, filter: filter)
        let todayStart = calendar.startOfDay(for: today)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
        let horizon48h = calendar.date(byAdding: .hour, value: 48, to: todayStart) ?? todayStart

        var suggestions = [MorningSuggestion]()
        for item in scoped where item.status == .todo || item.status == .doing {
            if let planned = item.planned, calendar.isDate(planned, inSameDayAs: todayStart) { continue }
            if item.planned == nil, schedules[item] != nil { continue }

            var tags = [MorningSuggestion.Tag]()
            if let deferDate = PlanTimeModel.deferDate(for: item, catalog: catalog),
               deferDate >= todayStart && deferDate < tomorrowStart {
                tags.append(.deferredToday)
            }
            if let due = item.due, due >= todayStart && due <= horizon48h {
                tags.append(.dueSoon)
            }
            if PlanTimeModel.isFlagged(item, catalog: catalog) {
                tags.append(.flagged)
            }
            if !tags.isEmpty {
                suggestions.append(MorningSuggestion(item: item, tags: tags))
            }
        }
        return suggestions.sorted { ($0.item.due ?? .distantFuture) < ($1.item.due ?? .distantFuture) }
    }

    static func eveningSummary(
        in snapshot: [PlanItem],
        today: Date,
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        filter: PlanFilter,
        calendar: Calendar = PlanPolicy.calendar
    ) throws -> EveningSnapshot {
        let (scoped, _) = try inScopeItems(snapshot, catalog: catalog, preferences: preferences, filter: filter)
        let todayStart = calendar.startOfDay(for: today)
        let todayEnd = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart

        let completed = scoped.filter { item in
            guard item.status == .done else { return false }
            if let at = item.completed, at >= todayStart && at < todayEnd { return true }
            if let planned = item.planned, calendar.isDate(planned, inSameDayAs: todayStart) { return true }
            return false
        }
        let remaining = scoped.filter { item in
            guard item.status == .todo || item.status == .doing, let planned = item.planned else { return false }
            return calendar.isDate(planned, inSameDayAs: todayStart)
        }
        let estimated = (completed + remaining).reduce(Int.zero) { total, item in
            total + (PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) ?? .zero)
        }
        let actual = (completed + remaining).reduce(Int.zero) { total, item in
            total + (item.actualMinutes ?? .zero)
        }
        return EveningSnapshot(
            completedToday: completed,
            remainingToday: remaining,
            totalEstimatedMinutes: estimated,
            totalActualMinutes: actual
        )
    }
}

struct DayMorningSheet: View {
    @ObservedObject var store: PlanStore
    let today: Date
    let filter: PlanFilter
    let catalog: OmniCatalog?
    let busy: [CalendarBusySpan]
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var step = 1
    @UIState private var carryoverActions = [UUID: DayRoutineModel.CarryoverAction]()
    @UIState private var pickedIDs = Set<UUID>()
    @UIState private var reason = "每日规划"
    @UIState private var error: String?

    private var carryover: [PlanItem] {
        (try? DayRoutineModel.carryover(
            in: store.items, today: today, catalog: catalog,
            preferences: store.preferences, filter: filter
        )) ?? []
    }

    private var suggestions: [DayRoutineModel.MorningSuggestion] {
        (try? DayRoutineModel.morningSuggestions(
            in: store.items, today: today, catalog: catalog,
            preferences: store.preferences, filter: filter
        )) ?? []
    }

    private var todayExistingItems: [PlanItem] {
        let dayStart = PlanPolicy.calendar.startOfDay(for: today)
        return store.items.filter { item in
            !item.missing && (item.status == .todo || item.status == .doing) &&
                item.planned.map { PlanPolicy.calendar.isDate($0, inSameDayAs: dayStart) } == true
        }
    }

    private var projectedCapacity: DayCapacitySummary {
        let dayStart = PlanPolicy.calendar.startOfDay(for: today)
        var simulated = todayExistingItems
        for item in carryover where carryoverActions[item.id] == .today {
            var copy = item; copy.planned = dayStart; simulated.append(copy)
        }
        for suggestion in suggestions where pickedIDs.contains(suggestion.id) {
            var copy = suggestion.item; copy.planned = dayStart; simulated.append(copy)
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
        VStack(spacing: .zero) {
            HStack {
                Label("每日早规划", systemImage: "sunrise").font(.title3.weight(.semibold))
                Spacer()
                Picker("步骤", selection: $step) {
                    Text("1. 清理昨日遗留 (\(carryover.count))").tag(1)
                    Text("2. 精选今日重点 (\(suggestions.count))").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(PlannerLayout.margin)
            Divider()

            HStack(spacing: .zero) {
                ScrollView {
                    VStack(alignment: .leading, spacing: MistLayout.interval) {
                        if step == 1 {
                            carryoverSection
                        } else {
                            suggestionsSection
                        }
                    }
                    .padding(PlannerLayout.margin)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.paper)

                Divider()
                capacitySidebar
            }

            Divider()
            HStack(spacing: MistLayout.interval) {
                TextField("改期原因", text: $reason)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text("涉及 OmniFocus 任务将仅更新本机排期，可在任务详情同步外部。")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if step == 1 && !suggestions.isEmpty {
                    Button("下一步") { step = 2 }
                }
                Button("确认应用", action: applyChanges)
                    .mistPrimaryAction()
                    .disabled(changeCount == 0)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: 54)
        }
        .frame(width: 780, height: 520)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    @ViewBuilder
    private var carryoverSection: some View {
        if carryover.isEmpty {
            BlankState(symbol: "checkmark.seal", title: "没有昨日未完任务", detail: "可以直接进入下一步挑选今日重点。")
        } else {
            ForEach(carryover) { item in
                let action = carryoverActions[item.id] ?? .skip
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    HStack {
                        Text(verbatim: item.title).font(.headline).lineLimit(1)
                        Spacer()
                        if let planned = item.planned {
                            Text("原定 \(planned.formatted(Desktop.dateFormat))")
                                .font(.caption).foregroundStyle(Ink.secondary)
                        }
                        if let due = item.due {
                            Text("截止 \(due.formatted(Desktop.dateFormat))")
                                .font(.caption).foregroundStyle(due < today ? PlanCalendarLayout.amber : Ink.secondary)
                        }
                    }
                    HStack(spacing: MistLayout.compact) {
                        ForEach(DayRoutineModel.CarryoverAction.allCases) { option in
                            let target = DayRoutineModel.targetDate(for: option, today: today)
                            let conflicts = target.map { PlanDeadline.conflicts(day: $0, due: item.due) } ?? false
                            let disabled = conflicts || (option == .cancel && item.origin == .omniFocus)
                            Button {
                                carryoverActions[item.id] = option
                                error = nil
                            } label: {
                                Text(option.rawValue)
                                    .font(.caption)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .foregroundStyle(action == option ? Ink.sheet : (disabled ? Ink.secondary.opacity(0.45) : Ink.primary))
                                    .background(action == option ? Ink.accent : Ink.sheet, in: Capsule())
                                    .overlay { Capsule().strokeBorder(Ink.edge, lineWidth: MistLayout.separator) }
                            }
                            .buttonStyle(.plain)
                            .disabled(disabled)
                            .help(conflicts ? PlanDeadline.exceeded.message : option.rawValue)
                        }
                    }
                }
                .padding(MistLayout.interval)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    @ViewBuilder
    private var suggestionsSection: some View {
        if suggestions.isEmpty {
            BlankState(symbol: "sun.max", title: "暂无推荐加入项", detail: "当前范围内没有今日解冻、48 小时内截止或旗标待办。")
        } else {
            ForEach(suggestions) { suggestion in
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

    private var capacitySidebar: some View {
        let cap = projectedCapacity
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
            Text("待提交变更：\(changeCount) 项").font(.callout.weight(.medium))
            Spacer()
        }
        .padding(PlannerLayout.margin)
        .frame(width: 220)
        .background(Ink.sheet)
    }

    private var changeCount: Int {
        let carry = carryoverActions.values.filter { $0 != .skip }.count
        return carry + pickedIDs.count
    }

    private func applyChanges() {
        let todayStart = PlanPolicy.calendar.startOfDay(for: today)
        let explanation = reason.clean.isEmpty ? "每日规划" : reason.clean
        var updates = [(before: PlanItem, after: PlanItem, reason: String)]()
        for item in carryover {
            guard let action = carryoverActions[item.id], action != .skip else { continue }
            var next = item
            switch action {
            case .today, .tomorrow, .nextMonday:
                next.planned = DayRoutineModel.targetDate(for: action, today: todayStart)
            case .unschedule:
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
            var next = suggestion.item
            next.planned = todayStart
            updates.append((suggestion.item, next, explanation))
        }
        guard !updates.isEmpty else { dismiss(); return }
        do {
            try store.commitBatch(updates, version: store.generation)
            finish("已完成每日早规划，更新 \(updates.count) 项任务。")
        } catch {
            self.error = error.localizedDescription
        }
    }
}
