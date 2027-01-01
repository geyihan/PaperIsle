import Foundation
import SwiftUI
import OSLog

enum PlannerDisplayPolicy {
    static let calendarSortKey = "PaperIsle.calendar.sortPreset"
    static let quadrantSortKey = "PaperIsle.quadrants.sortPreset"
    static let defaultOrder = "默认顺序"
    static let sortSymbol = "arrow.up.arrow.down"
    static let errorSymbol = "gauge.with.dots.needle.0percent"
    static let loadUnavailable = "无法核对当前排期负载，任务仍可正常查看。"
    static let changedZone = "部分分段排期使用了其他时区，请核对时区后再查看负载。"
    static let list = "list"
    static let columns = "columns"

    static func label(_ sort: TaskBoardSortPreset, board: Bool) -> String {
        !board && sort == .manual ? defaultOrder : sort.rawValue
    }
}

struct PlannerSortChoices: View {
    @Binding var raw: String
    var board = false
    var changed: () -> Void = {}

    var body: some View {
        ForEach(TaskBoardSortPreset.allCases) { sort in
            Button {
                guard TaskBoardSortPreset.resolve(raw) != sort else { return }
                raw = sort.rawValue
                changed()
                PlanWorkflow.log.debug("Planner display sort changed, order=\(sort.rawValue, privacy: .public)")
            } label: {
                let title = PlannerDisplayPolicy.label(sort, board: board)
                if TaskBoardSortPreset.resolve(raw) == sort {
                    Label(title, systemImage: ProjectHeadingUI.selected)
                } else { Text(title) }
            }
        }
    }
}

/// Failure to calculate a secondary indicator must not hide an otherwise
/// valid board or expose yesterday's calendar after a scope change.
enum PlannerCapacityReadout: Sendable {
    case hidden, unavailable, changedZone, ready(PlannerVisibleCapacity)

    static func background(_ compute: @escaping @Sendable () throws -> PlannerVisibleCapacity?) async -> Self {
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try reading(compute)
        }
        return await withTaskCancellationHandler {
            (try? await worker.value) ?? .hidden
        } onCancel: { worker.cancel() }
    }

    static func reading(_ compute: () throws -> PlannerVisibleCapacity?) throws -> Self {
        do {
            guard let load = try compute() else { return .hidden }
            return .ready(load)
        } catch is CancellationError {
            throw CancellationError()
        } catch PlannerVisibleCapacity.Issue.changedZone {
            PlanArchivePolicy.log.notice("Visible capacity requires time zone review")
            return .changedZone
        } catch {
            PlanArchivePolicy.log.error("Planner capacity unavailable for displayed scope")
            return .unavailable
        }
    }

    @MainActor @ViewBuilder var indicator: some View {
        switch self {
        case .hidden: EmptyView()
        case .ready(let load):
            if load.days.contains(where: { $0.meetingMinutes > .zero }) &&
                (!CalendarBusyFeed.readable || !CalendarBusyFeed.enabled) {
                warning(PlannerDisplayPolicy.loadUnavailable)
            } else { PlannerLoadIndicator(load: load) }
        case .unavailable: warning(PlannerDisplayPolicy.loadUnavailable)
        case .changedZone: warning(PlannerDisplayPolicy.changedZone)
        }
    }

    @MainActor private func warning(_ text: String) -> some View {
        Image(systemName: PlannerDisplayPolicy.errorSymbol).foregroundStyle(.orange)
            .help(text).accessibilityLabel(text)
    }
}

extension PlanCalendarSnapshot {
    func loadReadout(_ request: PlanRequest) -> PlannerCapacityReadout {
        let filter = request.filter
        guard filter.scope != .review && filter.scope != .unscheduled && request.activeBreakdown == nil else {
            return .hidden
        }
        let range = filter.interval
        guard !capacityNeedsReview else { return .changedZone }
        let days = projection.dayCapacities.values.filter { $0.date >= range.start && $0.date < range.end }
        guard !days.isEmpty else { return .hidden }
        guard let load = try? PlannerVisibleCapacity(days: days, warning: calendar.status.warning) else {
            return .unavailable
        }
        return .ready(load)
    }
}

struct TaskBoardLaneLoad: View {
    private enum UI {
        static let nearFraction = 0.8
        static let labelScale: CGFloat = 0.8
        static let statusPriority: Double = 1
        static let capacity = "范围内在制"
        static let unlimited = "无上限"
        static let separator = " · "
        static let barHeight: CGFloat = 3
        static let trackOpacity = 0.15
        static let over = "超出"
    }

    let count: Int
    let limit: Int?
    let estimate: Int

    enum Level: Equatable { case normal, near, full, over }
    var level: Level {
        guard let limit, limit > .zero else { return .normal }
        if count > limit { return .over }
        if count == limit { return .full }
        return Double(count) / Double(limit) >= UI.nearFraction ? .near : .normal
    }

    private var status: String {
        switch level {
        case .normal: return ""
        case .near: return TaskBoardUI.nearingLimit
        case .full: return TaskBoardUI.atLimit
        case .over: return UI.over + String(count - (limit ?? count))
        }
    }

    private var tint: Color {
        switch level {
        case .normal: Ink.secondary
        case .near, .full: .orange
        case .over: .red
        }
    }

    var body: some View {
        let limitText = limit.map { String($0) } ?? UI.unlimited
        let places = UI.capacity + " \(count) / " + limitText
        let time = TaskBoardUI.estimatedLoad + " " + PlanTimeModel.formatMinutes(estimate)
        let caption = [places, status, estimate > .zero ? time : ""].filter { !$0.isEmpty }.joined(separator: UI.separator)
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack(spacing: MistLayout.compact) {
                Text(places).lineLimit(TaskBoardUI.single).minimumScaleFactor(UI.labelScale)
                if !status.isEmpty { Text(status).fixedSize().layoutPriority(UI.statusPriority) }
            }
            if let limit, limit > .zero {
                let fraction = CGFloat(min(max(.zero, count), limit)) / CGFloat(limit)
                GeometryReader { geometry in
                    Capsule().fill(Ink.secondary.opacity(UI.trackOpacity))
                        .overlay(alignment: .leading) {
                            Capsule().fill(level == .normal ? Ink.accent : tint)
                                .frame(width: geometry.size.width * fraction)
                        }
                }.frame(height: UI.barHeight)
            }
            if estimate > .zero { Text(time).lineLimit(TaskBoardUI.single).foregroundStyle(Ink.secondary) }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(tint)
        .help(caption).accessibilityElement(children: .ignore).accessibilityLabel(caption)
    }
}
