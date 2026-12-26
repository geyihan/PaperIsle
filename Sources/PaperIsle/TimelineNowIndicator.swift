import SwiftUI

struct TimelineNowIndicator: View {
    private enum Metrics {
        static let dotSize: CGFloat = 8
        static let lineHeight: CGFloat = 1
        static let dotOpacity: Double = 0.9
        static let lineOpacity: Double = 0.75
    }

    let day: Date
    let hourHeight: CGFloat
    var leading: CGFloat = .zero
    var fixedDate: Date? = nil

    var body: some View {
        Group {
            if let fixedDate {
                indicator(for: fixedDate)
            } else {
                TimelineView(.everyMinute) { context in
                    indicator(for: context.date)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func offset(day: Date, now: Date, hourHeight: CGFloat) -> CGFloat? {
        guard hourHeight.isFinite, hourHeight > .zero else { return nil }
        guard (try? PlanPolicy.validateDate(day)) != nil,
              let clock = PlanClock(date: now) else {
            return nil
        }
        guard PlanPolicy.calendar.isDate(day, inSameDayAs: now) else {
            return nil
        }
        let y = DayTimelineLayout.y(forMinute: clock.totalMinutes, hourHeight: hourHeight)
        return y.isFinite ? y : nil
    }

    private var safeLeading: CGFloat {
        leading.isFinite ? max(.zero, leading) : .zero
    }

    @ViewBuilder
    private func indicator(for now: Date) -> some View {
        if let y = Self.offset(day: day, now: now, hourHeight: hourHeight) {
            HStack(spacing: .zero) {
                Circle()
                    .fill(Color.red.opacity(Metrics.dotOpacity))
                    .frame(width: Metrics.dotSize, height: Metrics.dotSize)
                Rectangle()
                    .fill(Color.red.opacity(Metrics.lineOpacity))
                    .frame(height: Metrics.lineHeight)
                    .frame(maxWidth: .infinity)
            }
            .padding(.leading, safeLeading)
            .frame(maxWidth: .infinity, minHeight: .zero, idealHeight: .zero, maxHeight: .zero, alignment: .leading)
            .offset(y: y)
        }
    }
}
