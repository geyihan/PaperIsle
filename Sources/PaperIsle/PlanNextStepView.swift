import SwiftUI

struct PlanNextStepView: View {
    private enum UI {
        static let indicator = "累计实际用时占整项估时的比例，不代表任务完成度"
        static let next = "下次 ", waiting = "尚未排期", active = PlanExecution.Phase.current.label
        static let arrange = "安排下次", supplement = "待补 "
        static let review = "需核对原排期"
        static let reviewHint = "请核对已排时段和估时，未执行的时段可在任务详情中改期。"
        static let time = Desktop.dateFormat.hour().minute()
        static func gap(_ days: Int) -> String { "\(days) 天未记录投入" }
        static func amount(_ seconds: Int, _ minutes: Int) -> String {
            "累计投入 \(PlanWorkFormat.duration(seconds)) / \(PlanTimeModel.formatMinutes(minutes))"
        }
    }

    let step: PlanNextStep
    let showProgress: Bool
    let showReminder: Bool
    let perform: ((PlanNextStep.Action) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            if showProgress, let minutes = step.estimateMinutes, let progress = step.progress {
                ProgressView(value: progress).progressViewStyle(.linear).tint(Ink.accent)
                    .accessibilityLabel(UI.indicator).help(UI.indicator)
                Text(UI.amount(step.actualSeconds, minutes)).monospacedDigit().help(UI.indicator)
            }
            if showReminder {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MistLayout.interval) { reminder; action }.fixedSize()
                    VStack(alignment: .leading, spacing: MistLayout.compact) { reminder; action }
                }
            } else { action }
        }
        .font(.caption).foregroundStyle(Ink.secondary)
    }

    @ViewBuilder private var reminder: some View {
        if let next = step.nextStart {
            Text(UI.next + next.formatted(step.nextHasTime ? UI.time : Desktop.dateFormat))
        } else if step.active {
            Text(UI.active)
        } else if let days = step.idleDays {
            Text(UI.gap(days)).foregroundStyle(.orange)
        } else if step.unscheduled {
            Text(UI.waiting)
        }
    }

    @ViewBuilder private var action: some View {
        if step.needsScheduleReview {
            Text(UI.review).help(UI.reviewHint)
        } else if step.action == .append, let gap = step.gapMinutes {
            let title = UI.supplement + PlanTimeModel.formatMinutes(gap)
            if let perform { Button(title) { perform(.append) }.buttonStyle(.link).foregroundStyle(Ink.accent) }
            else { Text(title) }
        } else if showReminder, step.action == .schedule, let perform {
            Button(UI.arrange) { perform(.schedule) }.buttonStyle(.link).foregroundStyle(Ink.accent)
        }
    }
}
