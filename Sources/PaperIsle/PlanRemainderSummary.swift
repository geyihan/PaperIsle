import SwiftUI

struct WeekRemainderLabel: Equatable {
    enum Copy {
        static let actualPrefix = "实际投入 "
        static let futurePrefix = "未来已排 "
        static let gapPrefix = "需补排 "
        static let noRecord = "未记录"
        static let unestimated = "需补排 待核对"
        static let active = "当前时段尚未结束，结束后再核对"
    }

    let actual: String
    let future: String
    let gap: String
    let isUnestimated: Bool
    let activeNotice: String?

    init(actualSeconds: Int, futureMinutes: Int, gapMinutes: Int?, active: Bool) {
        actual = Copy.actualPrefix + (actualSeconds > .zero ? PlanWorkFormat.duration(actualSeconds) : Copy.noRecord)
        future = Copy.futurePrefix + PlanTimeModel.formatMinutes(max(.zero, futureMinutes))
        if let gapMinutes {
            gap = Copy.gapPrefix + PlanTimeModel.formatMinutes(max(.zero, gapMinutes))
            isUnestimated = false
        } else {
            gap = Copy.unestimated
            isUnestimated = true
        }
        activeNotice = active ? Copy.active : nil
    }

}

/// The five values describe one execution before applying a proposed change.
/// Keep each label with its number as the available row width shrinks.
struct PlanRemainderSummary: View {
    private enum Copy {
        static let estimate = "预计 ", remaining = "剩余工作量 "
        static let unknown = "未估时", pending = "待核对"
    }

    let remainder: PlanRemainder

    var body: some View {
        let label = WeekRemainderLabel(actualSeconds: remainder.actualSeconds, futureMinutes: remainder.futureMinutes,
                                       gapMinutes: remainder.gapMinutes, active: remainder.active)
        let estimate = Copy.estimate + (remainder.estimateMinutes.map(PlanTimeModel.formatMinutes) ?? Copy.unknown)
        let remaining = Copy.remaining + (remainder.remainingMinutes.map(PlanTimeModel.formatMinutes) ?? Copy.pending)
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            pair(estimate, label.actual)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: MistLayout.interval) {
                    Text(remaining)
                    Text(label.future)
                    gap(label)
                }.fixedSize()
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    pair(remaining, label.future)
                    gap(label)
                }
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Ink.secondary)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pair(_ left: String, _ right: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: MistLayout.interval) { Text(left); Text(right) }.fixedSize()
            VStack(alignment: .leading, spacing: MistLayout.compact) { Text(left); Text(right) }
        }
    }

    @ViewBuilder private func gap(_ label: WeekRemainderLabel) -> some View {
        if let notice = label.activeNotice {
            Text(notice)
        } else {
            Text(label.gap).fontWeight(.medium)
                .foregroundStyle(label.isUnestimated ? PlanCalendarLayout.amber : Ink.accent)
        }
    }
}

