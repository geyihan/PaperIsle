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
            if day.conflicts > .zero { parts.append("\(day.conflicts) 项时间受限") }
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

    @ObservedObject var store: PlanStore
    let omniEnabled: Bool
    let changes: [UUID: Date]
    let version: UUID
    let skipped: Int
    let applyTitle: String
    var enabled = true
    let apply: () -> Void

    @UIState private var token = UUID()
    @UIState private var loaded: Request?
    @UIState private var confirmation: Request?
    @UIState private var snapshot: Snapshot?
    @UIState private var issue: String?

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
                        var next = request
                        next.token = UUID()
                        confirmation = next
                        token = next.token
                    }
                    .themedPrimary().disabled(!enabled || value.conflictCount > .zero)
                }
                rows(value.days)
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
        issue = nil
        do {
            guard store.issue == nil, store.generation == request.version else { throw PlanArchivePolicy.stale }
            guard skipped >= .zero, skipped <= store.items.count - changes.count else { throw PlanPolicy.invalid }
            let catalog = request.omniEnabled ? store.catalog : nil
            let work = Task.detached(priority: .userInitiated) { [
                items = store.items, constraints = store.catalog, dependencies = store.dependencies,
                settings = store.preferences.effectiveCapacity
            ] in
                try Task.checkCancellation()
                let range = try MoveCapacity.range(for: request.changes)
                let state = CalendarState()
                let busy = state.settings.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
                let capacity = try MoveCapacity(items: items, changes: request.changes, catalog: catalog,
                                                constraintCatalog: constraints, dependencies: dependencies,
                                                settings: settings, busy: busy)
                return Snapshot(capacity: capacity, calendar: state)
            }
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                              onCancel: { work.cancel() })
            guard !Task.isCancelled, token == request.token else { return }
            guard request.version == store.generation, store.issue == nil else { throw PlanArchivePolicy.stale }
            guard request.zone == .current, next.calendar == CalendarState() else { throw UI.stale }
            snapshot = next
            loaded = request
            guard let reviewed else { return }
            guard reviewed == next else {
                issue = UI.changed
                PlanArchivePolicy.log.info("Batch move capacity changed before confirmation")
                return
            }
            guard submitting, enabled, next.capacity.conflictCount == .zero else { return }
            try store.checkRevision(request.version)
            guard request.zone == .current, next.calendar == CalendarState() else { throw UI.stale }
            PlanArchivePolicy.log.info("Batch capacity confirmed, tasks=\(request.changes.count), days=\(next.capacity.days.count)")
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
