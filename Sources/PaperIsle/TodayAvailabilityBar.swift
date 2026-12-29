import AppKit
import SwiftUI
import OSLog

/// Search and project selectors intentionally do not change free time.
/// Build from the same complete reservations and mirror-free feed as smart scheduling.
struct TodayAvailability: Sendable {
    let range: DateInterval
    let days: [GanttSlotPlan.Day]
    let meetings: [DateInterval]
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
        meetings = plan.usedCalendar ? CalendarBusyEngine.clampedIntervals(on: now, spans: feed.spans) : []
        usesCalendar = plan.usedCalendar
        floating = plan.hasFloatingWork
        hasDefaults = plan.hasDefaultBlocks
    }

    func windows(at now: Date) throws -> [DateInterval] {
        guard range.start <= now, now < range.end else { throw PlanArchivePolicy.stale }
        return try TodayOpenWindows(days: days, now: now).windows
    }

    /// These are alternative clock windows, not additive promises of capacity.
    func openings(at now: Date, scope: TodayOpenWindows.Scope = .timeline) throws -> [DateInterval] {
        guard range.start <= now, now < range.end,
              let minutes = Int(exactly: range.duration / GanttSlotPlan.secondsPerMinute) else {
            throw PlanArchivePolicy.stale
        }
        return try TodayOpenWindows(days: days.map { .init(gaps: $0.gaps, availableMinutes: minutes) },
                                    now: now, scope: scope).windows
    }

    var availableForNew: Int {
        switch capacity.mode {
        case .hours: max(.zero, capacity.availableMinutes - capacity.scheduledMinutes)
        case .count: max(.zero, capacity.dailyCountLimit - capacity.scheduledCount)
        }
    }

    var newTaskMinutes: Int {
        switch capacity.mode {
        case .hours: availableForNew
        case .count: availableForNew > .zero ? capacity.dailyWorkMinutes : .zero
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
        static let agenda = "今日时间轴", add = "在空档新建本地任务", full = "今天的容量已满"
        static let fullDay = "打开完整日历", smallPlus = "plus.circle", hint = "点空档新建，或拖入左侧任务排期"
        static let choose = "text.badge.plus", calendar = "arrow.up.forward.square", stale = "拖动来源或空档已变化，请重新选择。"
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
    var agenda: TodayAgendaProjection?
    var listScope: OmniTodayScope = .all
    var focused: TodayAgenda.Focus?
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
        var preferred: UUID?
        var creationLimit: Int?
    }
    private var scope: TodaySlotPlan.Scope {
        .init(version: store.generation, enabled: enabled, pending: pending, filter: filter, origin: origin)
    }

    var body: some View {
        let request = input
        Group {
            if let agenda {
                sidebar(agenda, request: request)
            } else {
                horizontal(request)
            }
        }
        .popover(item: $opening) { selection in
            if let workspace {
                let finish: (UUID?) -> Void = { id in
                    guard opening?.id == selection.id else { return }
                    opening = nil
                    if let id { scheduled?(id) }
                }
                if let maximum = selection.creationLimit {
                    TodayQuickTaskPanel(model: workspace, store: store, scope: selection.scope, opening: selection.interval,
                        maximum: maximum, isCurrent: { opening?.id == selection.id }, finish: finish)
                } else {
                    TodaySlotPanel(model: workspace, store: store, scope: selection.scope, opening: selection.interval,
                        isCurrent: { opening?.id == selection.id }, finish: finish, preferredTask: selection.preferred)
                }
            }
        }
        .onChange(of: listScope) { _, _ in opening = nil }
        .onChange(of: scope) { _, _ in opening = nil }
        .onChange(of: revision) { _, _ in opening = nil }
        .task(id: request) { await load(request) }
        .onReceive(CalendarBusyFeed.changes) { _ in revision = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in revision = UUID() }
    }

    private func horizontal(_ request: Input) -> some View {
        HStack(spacing: MistLayout.interval) {
            Label(UI.heading, systemImage: UI.icon).fontWeight(.medium).fixedSize().help(UI.tip)
            if loaded != request {
                Text(UI.loading).foregroundStyle(Ink.secondary)
            } else if let availability {
                TimelineView(.everyMinute) { context in
                    if let spans = try? availability.openings(at: max(context.date, .now), scope: .suggestions) {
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
    }

    private func sidebar(_ agenda: TodayAgendaProjection, request: Input) -> some View {
        let source = loaded == request ? availability : nil
        let rows = agenda.blocks(in: listScope)
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.gap) {
                Label(UI.agenda, systemImage: UI.timelineIcon).font(.headline)
                Spacer()
                if let source {
                    Text(UI.additional(source)).font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
                        .help(source.capacity.tooltip + OmniTodayUI.separator + UI.tip)
                }
                IconButton(UI.calendar, UI.fullDay, action: showTimeline)
            }
            .padding(.horizontal, MistLayout.interval).padding(.top, MistLayout.gap)
            TimelineView(.everyMinute) { context in
                let now = max(context.date, Date.now)
                let free = try? source?.openings(at: now)
                let windows = listScope == .completed ? [] : (free ?? [])
                TodayAgendaView(blocks: rows, meetings: source?.meetings ?? [], windows: windows,
                    now: now, focused: focused, locate: { scheduled?($0) },
                    create: { slot in if let source { create(slot, source: source) } },
                    arrange: { slot in opening = Opening(interval: slot, scope: scope) },
                    drop: { payload, slot in
                        guard store.issue == nil, loaded == input, opening == nil,
                              TodayAgenda.accepts(payload, session: agenda.session, version: store.generation,
                                  visible: agenda.draggable, opening: slot, windows: windows, now: .now),
                              let task = payload.first?.taskID else {
                            workspace?.notify(UI.stale)
                            return false
                        }
                        opening = Opening(interval: slot, scope: scope, preferred: task)
                        return true
                    })
                if listScope != .completed {
                    Text(loaded != request ? UI.loading : (free == nil ? UI.unavailable : (windows.isEmpty ? UI.none : UI.hint)))
                        .font(.caption).foregroundStyle(Ink.secondary).padding(.horizontal, MistLayout.interval)
                }
            }
            if let source {
                let info = [source.usesCalendar ? UI.included : UI.local, source.floating ? UI.floating : nil,
                            source.hasDefaults ? UI.defaults : nil].compactMap { $0 }.joined(separator: OmniTodayUI.separator)
                Text(info).foregroundStyle(Ink.secondary).font(.caption).help(info)
                    .padding(.horizontal, MistLayout.interval)
            }
        }
        .padding(.bottom, MistLayout.interval).background(Ink.paper)
    }

    private func create(_ interval: DateInterval, source: TodayAvailability) {
        guard workspace != nil, loaded == input, store.issue == nil,
              let room = Int(exactly: interval.duration / GanttSlotPlan.secondsPerMinute) else { return }
        let limit = min(room, source.newTaskMinutes)
        guard limit > .zero else { workspace?.notify(UI.full); return }
        opening = Opening(interval: interval, scope: scope, creationLimit: limit)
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
                        Image(systemName: UI.choose).font(.caption.weight(.medium))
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
                Button { create(interval, source: source) } label: {
                    Image(systemName: UI.smallPlus)
                }.buttonStyle(.plain).help(UI.add).accessibilityLabel(UI.add + OmniTodayUI.separator + UI.label(interval))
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
