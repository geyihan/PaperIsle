import SwiftUI
import IsleCore
import OSLog

/// Both local move flows keep their own drafts and write transactions. A read
/// can authorize only the explicit confirmation that started that exact read.
struct MoveCapacityPreview: View {
    private enum UI {
        static let heading = "目标日容量 · 全部计划"
        static let hint = "汇总所有项目的未完成任务。分段任务按当天各段时长，其余按估时，未估时任务单列。重叠的日历忙碌时段只扣一次。"
        static let closed = "日历已关闭"
        static let unknown = "时间余量未知"
        static let validating = "正在核对目标日容量…"
        static let refresh = "重新核对"
        static let changed = "日程或容量已变化。请核对更新后的预览，再次确认。"
        static let stale = Problem("日历或时区已变化，请重新核对容量。")
        static let rowHeight: CGFloat = 24
        static let visibleRows = 3
        static let skip = "移出冲突项"
        static let remove = "移出"
        static let permitOverlap = "已核对重叠，仍按此安排"
        static let permitUnknown = "日历未核实，仍按此安排"
        static let permitBoth = "已核对重叠，日历未核实，仍按此安排"
        static let dateOnly = "仅日期"
        static let restricted = "时刻或日期受限"
        static let clockUnavailable = "时刻无效"
        static let arrow = " → "
        static let task = "任务"
        static let meeting = "日历"
        static func overlap(_ name: String, _ start: String, _ end: String, _ minutes: Int) -> String {
            "\(name)首处重叠 \(start)–\(end)（\(minutes) 分钟）"
        }
        static func acknowledgement(_ value: MoveCapacity) -> String {
            if value.unverified.isEmpty { return permitOverlap }
            return value.overlaps.isEmpty ? permitUnknown : permitBoth
        }
        static func skipped(_ count: Int) -> String { "跳过 \(count) 项时间冲突" }
        static func overloaded(_ count: Int) -> String { "\(count) 天超载" }

        static func detail(_ day: MoveCapacity.Day) -> String {
            let summary = day.after
            let date = PlanCalendarLayout.weekday(day.date) + " " + WeekPolicy.key(day.date)
            var parts = [date, "移入 \(day.incoming) 项"]
            switch summary.mode {
            case .count:
                let left = day.remainingBefore ?? .zero
                parts += ["原余 \(left) 项", "调整后 \(summary.scheduledCount)/\(summary.dailyCountLimit) 项"]
            case .hours:
                let used = PlanTimeModel.formatMinutes(summary.scheduledMinutes)
                if let left = day.remainingBefore {
                    let net = PlanTimeModel.formatMinutes(summary.availableMinutes)
                    parts += ["原余 " + PlanTimeModel.formatMinutes(left), "调整后 \(used)/\(net)"]
                } else { parts += [unknown, "调整后已排 \(used)"] }
                if summary.meetingMinutes > .zero {
                    parts.append("日程 " + PlanTimeModel.formatMinutes(summary.meetingMinutes))
                }
            }
            if summary.isOverloaded {
                parts.append("超载")
            } else if let left = day.remainingAfter {
                parts.append("剩余 " + (summary.mode == .count ? "\(left) 项" : PlanTimeModel.formatMinutes(left)))
            }
            if summary.unestimatedCount > .zero { parts.append("\(summary.unestimatedCount) 项未估时") }
            if day.conflicts > .zero { parts.append("\(day.conflicts) 项冲突") }
            return parts.joined(separator: PlanCalendarLayout.separator)
        }
    }

    private struct Request: Equatable, Sendable {
        let version: UUID
        let generation: UUID
        let unavailable: Bool
        let omniEnabled: Bool
        let changes: [UUID: Date]
        let skipped: Int
        let zone = TimeZone.current
        var token: UUID
    }

    private struct CalendarState: Equatable, Sendable {
        let settings = CalendarBusyFeed.settings()
        let mirrors: UUID?
        let readable: Bool

        init() {
            mirrors = settings.enabled ? CalendarMirrorIndex.current.revision : nil
            readable = settings.enabled && CalendarBusyFeed.readable
        }
    }

    private struct Snapshot: Equatable, Sendable {
        let capacity: MoveCapacity
        let calendar: CalendarState
    }

    /// Snapshot observable state on the main actor. Calendar reads and
    /// simulation use only value types on the worker.
    private struct Calculation: Sendable {
        let request: Request
        let items: [PlanItem]
        let constraints: OmniCatalog?
        let dependencies: [PlanDependency]
        let settings: PlanCapacitySettings

        func run() throws -> Snapshot {
            try Task.checkCancellation()
            let state = CalendarState()
            let query: ((DateInterval) -> CalendarBusyFeed.Result)?
            if state.settings.enabled { query = CalendarBusyFeed.query } else { query = nil }
            let capacity = try MoveCapacity(items: items, changes: request.changes,
                                            catalog: request.omniEnabled ? constraints : nil,
                                            constraintCatalog: constraints, dependencies: dependencies,
                                            settings: settings, query: query)
            return Snapshot(capacity: capacity, calendar: state)
        }
    }

    @ObservedObject var store: PlanStore
    let omniEnabled: Bool
    let changes: [UUID: Date]
    let version: UUID
    let skipped: Int
    let applyTitle: String
    var enabled = true
    var omit: ((Set<UUID>) -> Void)? = nil
    var checked: ((MoveCapacity?) -> Void)? = nil
    let apply: () -> Void

    @UIState private var token = UUID()
    @UIState private var loaded: Request?
    @UIState private var confirmation: Request?
    @UIState private var snapshot: Snapshot?
    @UIState private var issue: String?
    @UIState private var acknowledged: Request?

    static func timing(for item: PlanItem, target: Date, catalog: OmniCatalog?) -> String {
        guard let day = item.planned else { return UI.clockUnavailable }
        let old = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog)
        let original = WeekPolicy.key(day) + " " + (old?.label ?? UI.dateOnly)
        let next = MoveCapacity.clock(for: item, target: target, catalog: catalog)
        return original + UI.arrow + WeekPolicy.key(target) + " " + (next?.label ?? UI.dateOnly)
    }

    static func description(_ overlap: MoveCapacity.Overlap) -> String {
        func detail(_ name: String, _ interval: DateInterval?) -> String? {
            guard let interval, let start = PlanClock(date: interval.start), let end = PlanClock(date: interval.end)
            else { return nil }
            let minutes = Int(ceil(interval.duration / GanttSlotPlan.secondsPerMinute))
            return UI.overlap(name, start.label, end.label, minutes)
        }
        return [detail(UI.task, overlap.task), detail(UI.meeting, overlap.meeting)]
            .compactMap { $0 }.joined(separator: PlanCalendarLayout.separator)
    }

    var body: some View {
        let request = Request(version: version, generation: store.generation, unavailable: store.issue != nil,
                              omniEnabled: omniEnabled, changes: changes, skipped: skipped, token: token)
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if loaded != request {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(UI.validating).foregroundStyle(Ink.secondary)
                }
            } else if let value = snapshot?.capacity {
                HStack(spacing: MistLayout.interval) {
                    Text(UI.heading).fontWeight(.medium).help(UI.hint)
                    if value.status == .off { Text(UI.closed).foregroundStyle(Ink.secondary) }
                    if skipped > .zero { Text(UI.skipped(skipped)).foregroundStyle(PlanCalendarLayout.amber) }
                    let overloaded = value.days.filter(\.after.isOverloaded).count
                    if overloaded > .zero { Text(UI.overloaded(overloaded)).foregroundStyle(PlanCalendarLayout.amber) }
                    Spacer(minLength: .zero)
                    Button(applyTitle) {
                        guard value.permitsConfirmation(acknowledged: acknowledged == request) else { return }
                        var next = request
                        next.token = UUID()
                        confirmation = next
                        acknowledged = acknowledged == request ? next : nil
                        token = next.token
                    }
                    .themedPrimary().disabled(!enabled || !value.permitsConfirmation(acknowledged: acknowledged == request))
                }
                rows(value.days)
                if value.needsAcknowledgement || !value.restricted.isEmpty {
                    warnings(value, request: request)
                }
                if let warning = value.status.warning {
                    Text(warning).font(.caption).foregroundStyle(PlanCalendarLayout.amber).help(warning)
                }
            }
            if loaded == request, let issue {
                HStack {
                    Text(issue).foregroundStyle(PlanCalendarLayout.amber).help(issue)
                    if snapshot == nil { Button(UI.refresh) { token = UUID() } }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.callout)
        .task(id: request) { await load(request) }
        .onReceive(CalendarBusyFeed.changes) { _ in token = UUID() }
    }

    @ViewBuilder private func warnings(_ value: MoveCapacity, request: Request) -> some View {
        let ids = value.conflicts
        if checked == nil, !ids.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(store.items.filter { ids.contains($0.id) }) { item in
                        let detail = value.overlaps[item.id].map(Self.description) ?? UI.restricted
                        HStack(spacing: MistLayout.gap) {
                            Text(verbatim: item.title).lineLimit(1).help(item.title)
                            Spacer(minLength: .zero)
                            Text(verbatim: detail).monospacedDigit().font(.caption).help(detail)
                                .foregroundStyle(PlanCalendarLayout.amber)
                            if let omit, changes.count > 1 {
                                Button(UI.remove) { omit([item.id]) }
                            }
                        }
                    }
                }
            }.frame(height: UI.rowHeight * CGFloat(min(UI.visibleRows, ids.count)))
        }
        HStack(spacing: MistLayout.interval) {
            if value.needsAcknowledgement && value.restricted.isEmpty {
                Toggle(UI.acknowledgement(value), isOn: Binding(get: { acknowledged == request },
                    set: { acknowledged = $0 ? request : nil })).toggleStyle(.checkbox)
            }
            if let omit, !ids.isEmpty, ids.count < changes.count {
                Button(UI.skip) { omit(ids) }
            }
        }
    }

    @ViewBuilder private func rows(_ days: [MoveCapacity.Day]) -> some View {
        let content = VStack(alignment: .leading, spacing: .zero) {
            ForEach(days) { day in
                let detail = UI.detail(day)
                let color = day.conflicts > .zero ? Color.red : (day.after.isOverloaded ? PlanCalendarLayout.amber : Ink.primary)
                Text(verbatim: detail).foregroundStyle(color).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: UI.rowHeight, alignment: .leading)
                    .help(detail)
            }
        }.font(.caption)
        if days.count > UI.visibleRows {
            ScrollView { content }.frame(height: UI.rowHeight * CGFloat(UI.visibleRows))
        } else { content }
    }

    private func load(_ request: Request) async {
        guard !Task.isCancelled, token == request.token else { return }
        let reviewed = loaded?.changes == request.changes ? snapshot : nil
        let submitting = confirmation == request
        confirmation = nil
        if !submitting { acknowledged = nil }
        issue = nil
        checked?(nil)
        do {
            guard store.issue == nil, store.generation == request.version else { throw PlanArchivePolicy.stale }
            guard skipped >= .zero, skipped <= store.items.count - changes.count else { throw PlanPolicy.invalid }
            let input = Calculation(request: request, items: store.items, constraints: store.catalog,
                                    dependencies: store.dependencies, settings: store.preferences.effectiveCapacity)
            let work = Task.detached(priority: .userInitiated) { try input.run() }
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                              onCancel: { work.cancel() })
            guard !Task.isCancelled, token == request.token else { return }
            guard request.version == store.generation, store.issue == nil else { throw PlanArchivePolicy.stale }
            guard request.zone == .current, next.calendar == CalendarState() else { throw UI.stale }
            snapshot = next
            loaded = request
            checked?(next.capacity)
            guard let reviewed else { return }
            guard reviewed == next else {
                acknowledged = nil
                issue = UI.changed
                PlanArchivePolicy.log.info("Batch move capacity changed before confirmation")
                return
            }
            guard submitting, enabled, next.capacity.permitsConfirmation(acknowledged: acknowledged == request) else { return }
            try store.checkRevision(request.version)
            guard request.zone == .current, next.calendar == CalendarState() else { throw UI.stale }
            PlanArchivePolicy.log.info("Batch capacity confirmed, tasks=\(request.changes.count), days=\(next.capacity.days.count), collisions=\(next.capacity.overlaps.count), unverified=\(next.capacity.unverified.count)")
            apply()
        } catch {
            guard !Task.isCancelled, token == request.token else { return }
            snapshot = nil
            loaded = request
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Batch capacity unavailable, tasks=\(request.changes.count)")
        }
    }
}
