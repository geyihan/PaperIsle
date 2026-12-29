import AppKit
import SwiftUI
import OSLog

/// Search and project selectors intentionally do not change free time.
/// Build from the same complete reservations and mirror-free feed as smart scheduling.
struct TodayAvailability: Sendable {
    let range: DateInterval
    let days: [GanttSlotPlan.Day]
    let usesCalendar: Bool
    let floating: Bool
    let hasDefaults: Bool
    let capacity: DayCapacitySummary
    private let held: [UUID: Int]

    init(items: [PlanItem], catalog: OmniCatalog?, enabled: Bool, preferences: PlanPreferences,
         dependencies: [PlanDependency], version: UUID, now: Date, feed: CalendarBusyFeed.Result,
         includeCalendar: Bool, readable: Bool) throws {
        try PlanPolicy.validateDate(now)
        let range = PlanFilter(scope: .day, focus: now).interval
        let directory = enabled ? catalog : nil
        let board = try TaskBoardScope(items: items, catalog: directory, version: version,
                                       enabled: enabled, preferences: preferences, dependencies: dependencies, now: now)
        // A retained directory may only suppress stale or duplicate reservations.
        // Never borrow its event clocks, estimates or permissions offline.
        let excluded = enabled ? Set<UUID>() : try PlannerOfflineOccupancy.excluded(items: items, catalog: catalog)
        let occupied = try board.occupiedTasks(excluding: nil, items: items, catalog: directory,
                                               preferences: preferences, excludingStored: excluded)
        let plan = try GanttSlotPlan(range: range, now: now, settings: preferences.effectiveCapacity, feed: feed,
                                     enabled: includeCalendar, readable: readable, scheduled: occupied,
                                     catalog: directory, includeWeekends: true, meetingBudget: .civilDay,
                                     includeFullDays: true)
        guard let capacity = plan.capacitySummaries.first, capacity.date == range.start else { throw PlanPolicy.invalid }
        self.capacity = capacity
        self.held = plan.firstDayCredits
        self.range = range
        days = plan.days
        usesCalendar = plan.usedCalendar
        floating = plan.hasFloatingWork
        hasDefaults = plan.hasDefaultBlocks
    }

    func windows(at now: Date) throws -> [DateInterval] {
        guard range.start <= now, now < range.end else { throw PlanArchivePolicy.stale }
        return try TodayOpenWindows(days: days, now: now).windows
    }

    /// These are alternative clock windows, not additive promises of capacity.
    func openings(at now: Date) throws -> [DateInterval] {
        guard range.start <= now, now < range.end,
              let minutes = Int(exactly: range.duration / GanttSlotPlan.secondsPerMinute) else {
            throw PlanArchivePolicy.stale
        }
        return try TodayOpenWindows(days: days.map { .init(gaps: $0.gaps, availableMinutes: minutes) },
                                    now: now).windows
    }

    var availableForNew: Int {
        switch capacity.mode {
        case .hours: max(.zero, capacity.availableMinutes - capacity.scheduledMinutes)
        case .count: max(.zero, capacity.dailyCountLimit - capacity.scheduledCount)
        }
    }

    func allowedMinutes(for id: UUID) -> Int {
        switch capacity.mode {
        case .hours:
            return max(.zero, capacity.availableMinutes - capacity.scheduledMinutes + (held[id] ?? .zero))
        case .count:
            let samePlace = capacity.scheduledCount == capacity.dailyCountLimit && held[id] != nil
            return availableForNew > .zero || samePlace ? capacity.dailyWorkMinutes : .zero
        }
    }
}

struct TodayAvailabilityBar: View {
    private enum UI {
        static let heading = "空闲时段", timeline = "日时间轴", loading = "核对今天的安排…"
        static let timelineIcon = "calendar.day.timeline.left", icon = "clock"
        static let none = "今日无剩余空档", unavailable = "计划或日历占用未核实，暂不显示空档"
        static let local = "未计入 Apple 日历", included = "已核对 Apple 日历"
        static let floating = "含未定时任务", defaults = "部分时段按默认时长预留"
        static let tip = "时段已排除日历和任务占用。新增上限由全天容量决定，给已排日期的任务定时不重复扣减，同一任务当天分段只占一项。"
        static let arrange = "选择可安排的任务"
        static func additional(_ source: TodayAvailability) -> String {
            switch source.capacity.mode {
            case .hours: "日容量余 " + PlanTimeModel.formatMinutes(source.availableForNew)
            case .count: "日容量余 \(source.availableForNew) 项"
            }
        }
        static func label(_ value: DateInterval) -> String {
            value.start.formatted(OmniTodayUI.time) + OmniTodayUI.range + value.end.formatted(OmniTodayUI.time)
        }
    }

    private struct Input: Equatable, Sendable {
        let version: UUID
        let enabled: Bool
        let revision: UUID
        let zone: TimeZone
    }

    @ObservedObject var store: PlanStore
    let enabled: Bool
    let showTimeline: () -> Void
    var filter = OmniTodayIndex.Filter()
    var origin: PlanOrigin?
    var pending = false
    var workspace: Workspace?
    var scheduled: ((UUID) -> Void)?
    @UIState private var opening: Opening?
    @UIState private var revision = UUID()
    @UIState private var loaded: Input?
    @UIState private var availability: TodayAvailability?

    private var input: Input {
        Input(version: store.generation, enabled: enabled, revision: revision, zone: .current)
    }

    private struct Opening: Identifiable {
        let id = UUID()
        let interval: DateInterval
        let scope: TodaySlotPlan.Scope
    }
    private var scope: TodaySlotPlan.Scope {
        .init(version: store.generation, enabled: enabled, pending: pending, filter: filter, origin: origin)
    }

    var body: some View {
        let request = input
        HStack(spacing: MistLayout.interval) {
            Label(UI.heading, systemImage: UI.icon).fontWeight(.medium).fixedSize().help(UI.tip)
            if loaded != request {
                Text(UI.loading).foregroundStyle(Ink.secondary)
            } else if let availability {
                TimelineView(.everyMinute) { context in
                    if let spans = try? availability.openings(at: max(context.date, .now)) {
                        intervals(spans, source: availability)
                    } else { Text(UI.unavailable).foregroundStyle(Ink.secondary) }
                }
            } else { Text(UI.unavailable).foregroundStyle(Ink.secondary) }
            Spacer(minLength: .zero)
            Button(action: showTimeline) { Label(UI.timeline, systemImage: UI.timelineIcon) }
                .buttonStyle(.plain).fixedSize().foregroundStyle(Ink.accent)
        }
        .font(.callout).lineLimit(OmniTodayUI.line)
        .padding(.horizontal, PlannerLayout.margin).padding(.bottom, MistLayout.interval)
        .popover(item: $opening) { selection in
            if let workspace {
                TodaySlotPanel(model: workspace, store: store, scope: selection.scope, opening: selection.interval,
                    isCurrent: { opening?.id == selection.id },
                    finish: { id in
                        guard opening?.id == selection.id else { return }
                        opening = nil
                        if let id { scheduled?(id) }
                    })
            }
        }
        .onChange(of: scope) { _, _ in opening = nil }
        .onChange(of: revision) { _, _ in opening = nil }
        .task(id: request) { await load(request) }
        .onReceive(CalendarBusyFeed.changes) { _ in revision = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in revision = UUID() }
    }

    private func intervals(_ spans: [DateInterval], source: TodayAvailability) -> some View {
        let details = [source.usesCalendar ? UI.included : UI.local, source.floating ? UI.floating : nil,
                       source.hasDefaults ? UI.defaults : nil].compactMap { $0 }
        return HStack(spacing: MistLayout.interval) {
            if spans.isEmpty { Text(UI.none).foregroundStyle(Ink.secondary) }
            ForEach(spans, id: \.start) { interval in
                Button {
                    guard workspace != nil, loaded == input else { return }
                    opening = Opening(interval: interval, scope: scope)
                } label: {
                    HStack(spacing: MistLayout.gap) {
                        Image(systemName: OmniTodayUI.add).font(.caption.weight(.medium))
                        Text(UI.label(interval)).monospacedDigit()
                    }
                    .foregroundStyle(Ink.accent)
                    .padding(.horizontal, MistLayout.gap)
                    .padding(.vertical, MistLayout.verticalInset)
                    .background(Ink.selected, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
                .fixedSize().buttonStyle(.plain).help(UI.arrange)
                .accessibilityLabel(UI.arrange + OmniTodayUI.separator + UI.label(interval))
                .disabled(workspace == nil || store.issue != nil)
            }
            if !spans.isEmpty {
                Text(UI.additional(source)).font(.caption).fixedSize().foregroundStyle(Ink.secondary)
                    .help(source.capacity.tooltip + OmniTodayUI.separator + UI.tip)
            }
            Text(details.joined(separator: OmniTodayUI.separator))
                .font(.caption).foregroundStyle(Ink.secondary)
                .help(details.joined(separator: OmniTodayUI.separator))
        }
    }

    private func load(_ request: Input) async {
        let configuration = CalendarBusyFeed.settings()
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = store.catalog
        let check = store.reviewRevisionCheck()
        let now = Date.now, day = PlanFilter(scope: .day, focus: now).interval
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            try check()
            let feed = configuration.enabled ? CalendarBusyFeed.query(day) : .init(status: .off)
            let result = try TodayAvailability(items: items, catalog: catalog, enabled: request.enabled,
                preferences: preferences, dependencies: dependencies, version: request.version, now: now,
                feed: feed, includeCalendar: configuration.enabled,
                readable: configuration.enabled && CalendarBusyFeed.readable)
            try check()
            return result
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                              onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == input else { return }
            guard configuration == CalendarBusyFeed.settings(), !configuration.enabled || CalendarBusyFeed.readable,
                  value.range == day else { throw PlanArchivePolicy.stale }
            availability = value
        } catch {
            guard !Task.isCancelled, request == input else { return }
            availability = nil
            PlanArchivePolicy.log.notice("Today availability withheld because occupancy could not be verified")
        }
        loaded = request
        do { try await Task.sleep(for: .seconds(max(OmniTodayUI.minRefresh, day.end.timeIntervalSinceNow))) }
        catch { return }
        if request == input { revision = UUID() }
    }
}
