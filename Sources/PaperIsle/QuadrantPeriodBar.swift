import SwiftUI
import OSLog

/// The saved horizon remains readable by earlier versions. Months and explicit
/// dates exist only in this planner session, independently of board filters.
struct QuadrantPeriodCursor: Equatable {
    enum Choice: CaseIterable, Hashable {
        case day, week, month, all, upcoming, undated

        var unit: TaskBoardPeriod.Unit? {
            switch self {
            case .day: .day
            case .week: .week
            case .month: .month
            case .all, .upcoming, .undated: nil
            }
        }

        var horizon: PlanQuadrantHorizon {
            switch self {
            case .day: .today
            case .week: .currentWeek
            case .all, .month: .allActive
            case .upcoming: .nextSevenDays
            case .undated: .noDate
            }
        }

        var title: String { unit?.rawValue ?? horizon.rawValue }
    }

    let period: TaskBoardPeriod?
    let horizon: PlanQuadrantHorizon
    let today: Date

    var choice: Choice {
        if let period {
            switch period.unit {
            case .day: return .day
            case .week: return .week
            case .month: return .month
            }
        }
        switch horizon {
        case .today: return .day
        case .currentWeek: return .week
        case .allActive: return .all
        case .nextSevenDays: return .upcoming
        case .noDate: return .undated
        }
    }

    var current: TaskBoardPeriod? {
        guard let unit = choice.unit else { return nil }
        return TaskBoardPeriod(unit: unit, focus: period?.focus ?? today)
    }

    /// Explicit month and shifted dates are session-only. Relative choices use
    /// the saved horizon when the planner is opened again.
    var usesSavedHorizon: Bool { period == nil }

    func selecting(_ target: Choice, focus: Date? = nil) -> Self? {
        guard let unit = target.unit else {
            return Self(period: nil, horizon: target.horizon, today: today)
        }
        let next = TaskBoardPeriod(unit: unit, focus: focus ?? period?.focus ?? today)
        guard (try? next.validate()) != nil, (try? PlanPolicy.validateDate(today)) != nil else { return nil }
        // Relative day and week filters follow midnight without a stored date.
        let relative = unit != .month && next.contains(today)
        return Self(period: relative ? nil : next, horizon: target.horizon, today: today)
    }

    func shifted(_ steps: Int) -> Self? {
        guard let date = current?.shifting(steps) else { return nil }
        return selecting(choice, focus: date)
    }

    var reset: Self? { selecting(choice.unit == nil ? .day : choice, focus: today) }
}

struct QuadrantPeriodBar: View {
    @Binding var period: TaskBoardPeriod?
    @Binding var horizon: PlanQuadrantHorizon
    let today: Date
    var horizonChanged: ((PlanQuadrantHorizon) -> Void)? = nil
    private typealias Cursor = QuadrantPeriodCursor

    private enum UI {
        static let title = "四象限日期范围", today = "今天"
        static let previous = "上一时段", next = "下一时段"
        static let left = "chevron.left", right = "chevron.right"
        static let back = -1, forward = 1
    }

    private var cursor: Cursor { Cursor(period: period, horizon: horizon, today: today) }

    var body: some View {
        let value = cursor
        let previous = value.shifted(UI.back), next = value.shifted(UI.forward)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: MistLayout.gap) {
                picker(value).navigationSegments()
                navigation(value, previous: previous, next: next)
            }.fixedSize()
            HStack(spacing: MistLayout.compact) {
                picker(value).pickerStyle(.menu).labelsHidden()
                navigation(value, previous: previous, next: next)
            }.fixedSize()
            Menu {
                picker(value).pickerStyle(.inline)
                Divider()
                if value.current != nil {
                    Button(UI.previous) { apply(previous) }.disabled(previous == nil)
                    Button(UI.next) { apply(next) }.disabled(next == nil)
                }
                todayButton(value)
            } label: {
                Text(value.current?.title ?? value.choice.title).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityLabel(UI.title)
            .accessibilityValue(value.current?.title ?? value.choice.title)
        }
    }

    private func picker(_ value: Cursor) -> some View {
        Picker(UI.title, selection: Binding(get: { value.choice }, set: { @MainActor target in
            apply(value.selecting(target))
        })) {
            ForEach(Cursor.Choice.allCases, id: \.self) { choice in
                Text(choice.title).tag(choice)
            }
        }
    }

    @ViewBuilder private func navigation(_ value: Cursor, previous: Cursor?, next: Cursor?) -> some View {
        if let current = value.current {
            IconButton(UI.left, UI.previous) { apply(previous) }.disabled(previous == nil)
            Text(current.title).font(.callout.weight(.medium)).monospacedDigit()
            IconButton(UI.right, UI.next) { apply(next) }.disabled(next == nil)
        }
        todayButton(value).buttonStyle(.plain).foregroundStyle(Ink.accent)
    }

    private func todayButton(_ value: Cursor) -> some View {
        Button { apply(value.reset) } label: { Text(UI.today).navigationTarget() }
    }

    private func apply(_ next: Cursor?) {
        guard let next, next != cursor else { return }
        // Persist against the still-current page. Mutating either binding
        // first would invalidate the snapshot checked by the save callback.
        if next.usesSavedHorizon { horizonChanged?(next.horizon) }
        if next.horizon != horizon { horizon = next.horizon }
        if next.period != period { period = next.period }
        PlanWorkflow.log.debug("Quadrant date filter changed, explicit period=\(next.period != nil, privacy: .public)")
    }
}
