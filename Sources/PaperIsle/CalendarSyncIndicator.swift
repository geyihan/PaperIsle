import SwiftUI

/// A single verified preview for the whole configured workspace. The task
/// sheet and the indicator share the same writable destinations and counts.
struct CalendarSyncReport {
    let calendars: [String: String]
    let total: Int
    private(set) var changes = Int.zero
    private(set) var review = Int.zero

    init(rows: [CalendarSyncRow], calendars: [String: String]) {
        self.calendars = calendars
        total = rows.count
        for row in rows {
            switch row.syncFilter(in: calendars) {
            case .all: break
            case .changes: changes += 1
            case .review: review += 1
            }
        }
    }
}

enum CalendarSyncStatus: Equatable {
    case working, unknown, failed, empty, current, review(Int), changes(Int)

    init(report: CalendarSyncReport?, busy: Bool, failed: Bool) {
        if busy { self = .working }
        else if let report, report.review > .zero { self = .review(report.review) }
        else if failed { self = .failed }
        else if let report, report.changes > .zero { self = .changes(report.changes) }
        else if let report { self = report.total == .zero ? .empty : .current }
        else { self = .unknown }
    }

    var filter: CalendarSyncPanelPage.Filter {
        switch self {
        case .review: .review
        case .changes: .changes
        default: .all
        }
    }

    var count: Int? {
        switch self {
        case .review(let count), .changes(let count): count
        default: nil
        }
    }

    var title: String {
        switch self {
        case .working: "处理中"
        case .unknown: "待核对"
        case .failed: "同步异常"
        case .empty: "无排期"
        case .current: "已同步"
        case .review(let count), .changes(let count): "\(filter.rawValue) \(count)"
        }
    }

    var icon: String {
        switch self {
        case .review, .failed: CalendarBusyFeed.warningIcon
        case .changes, .unknown: "arrow.triangle.2.circlepath"
        case .current: "calendar.badge.checkmark"
        case .working: "hourglass"
        case .empty: "calendar"
        }
    }

    var tint: Color {
        switch self {
        case .review, .failed: .orange
        case .changes: Ink.accent
        default: Ink.secondary
        }
    }
}

struct CalendarSyncIndicator: View {
    @ObservedObject var controller: CalendarSyncController
    let compact: Bool
    let open: (CalendarSyncPanelPage.Filter) -> Void

    private enum Copy {
        static let scope = "Apple 日历任务同步 · 本机同步范围内的全部排期"
        static let action = "点按核对排期。刷新忙碌时段只更新时间网格。"
        static let failed = "部分任务未能核对。"

        static func counts(_ report: CalendarSyncReport) -> String {
            "共 \(report.total) 项 · 待同步 \(report.changes) 项 · 需处理 \(report.review) 项"
        }
    }

    private var hint: String {
        let status = controller.status
        var lines = [Copy.scope, status.title]
        if let report = controller.report, !controller.busy {
            lines.append(Copy.counts(report))
        }
        if controller.problem != nil { lines.append(Copy.failed) }
        lines.append(Copy.action)
        return lines.joined(separator: "\n")
    }

    var body: some View {
        let status = controller.status
        Button { open(controller.status.filter) } label: {
            HStack(spacing: MistLayout.compact) {
                Image(systemName: status.icon)
                if !compact {
                    Text(verbatim: status.title)
                } else if let count = status.count {
                    Text(count, format: .number)
                }
            }
            .monospacedDigit().foregroundStyle(status.tint).navigationTarget()
        }
        .buttonStyle(.plain).fixedSize()
        .help(hint)
        .accessibilityLabel(Text(verbatim: Copy.scope))
        .accessibilityValue(Text(verbatim: status.title))
    }
}
