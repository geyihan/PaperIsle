import SwiftUI
import IsleCore
import IslePlanning

/// Collapsible goal cycle commitment summary bar shown in the Week view
/// without altering existing `WeekPlanSummary` or `ProjectWeeklyGoals` metrics (Section 02 / 15).
struct WeekGoalSummaryStrip: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let weekStart: Date
    let openGoals: () -> Void

    private enum Policy {
        static let collapseKey = "PaperIsle.goals.weekSummaryCollapsed"
        static let maximumVisibleActions = 4
    }

    @AppStorage(Policy.collapseKey) private var collapsed = false

    private var matchingWindow: GoalWeekWindow? {
        guard let windows = try? GoalCycleCalendar.windows(for: cycle) else { return nil }
        guard let interval = PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: weekStart) else { return nil }
        return windows.first(where: {
            !$0.isReviewWeek && $0.start == interval.start && $0.endExclusive == interval.end
        })
    }

    var body: some View {
        if let win = matchingWindow {
            GoalWeekReader(model: model, store: planStore, goalStore: goalStore, cycle: cycle, week: win) { readout in
                strip(readout, week: win)
            }
        }
    }

    private func strip(_ readout: GoalWeekReadout, week win: GoalWeekWindow) -> some View {
        let summary = readout.summary
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: MistLayout.gap) {
                Button { collapsed.toggle() } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.caption2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed ? "展开周期目标摘要" : "收起周期目标摘要")

                Label("\(cycle.title) · 第 \(win.index)/\(cycle.executionWeeks) 周", systemImage: GoalsUI.icon)
                    .font(.caption.weight(.semibold))
                Text("· \(GoalsUI.weekCommitmentLabel) \(summary.state.fractionText)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Ink.accent)
                let rate = summary.state.rateText
                if rate != GoalCyclePolicy.uncommittedMark {
                    Text("(\(rate))").font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                if !summary.items.isEmpty {
                    Text(summary.isSettled ? "已结算" : "暂计").font(.caption2).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button("进入目标") { openGoals() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Ink.accent)
            }
            if !collapsed, !summary.items.isEmpty, !summary.hasRestrictedItems {
                HStack(spacing: MistLayout.gap) {
                    ForEach(summary.items.prefix(Policy.maximumVisibleActions)) { itemEval in
                        let title = readout.task(for: itemEval.commitment)?.title ?? "失联任务"
                        Label(title, systemImage: itemEval.verdict == .fulfilled ? "checkmark.circle.fill" : "circle")
                            .font(.caption2).lineLimit(1)
                            .foregroundStyle(itemEval.verdict == .fulfilled ? Ink.completion : Ink.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, MistLayout.interval).padding(.vertical, 6)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false)
        }
    }
}
