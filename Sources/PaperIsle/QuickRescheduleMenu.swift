import SwiftUI

enum QuickRescheduleOption: String, CaseIterable, Identifiable, Sendable {
    case today = "今天"
    case tomorrow = "明天"
    case dayAfter = "后天"
    case weekend = "本周末"
    case nextMonday = "下周一"
    case plus3Days = "+3 天"
    case plus1Week = "+1 周"
    case clear = "清除排期"

    var id: Self { self }
}

struct QuickRescheduleChoice: Identifiable, Equatable, Sendable {
    var id: QuickRescheduleOption { option }
    let option: QuickRescheduleOption
    let targetDay: Date?
    let disabled: Bool
    let reason: String?
}

enum QuickRescheduleModel {
    static func targetDate(
        for option: QuickRescheduleOption,
        item: PlanItem,
        today: Date,
        calendar: Calendar = PlanPolicy.calendar
    ) -> Date? {
        let todayStart = calendar.startOfDay(for: today)
        let base = item.planned.map { calendar.startOfDay(for: $0) } ?? todayStart
        switch option {
        case .today:
            return todayStart
        case .tomorrow:
            return calendar.date(byAdding: .day, value: 1, to: todayStart)
        case .dayAfter:
            return calendar.date(byAdding: .day, value: 2, to: todayStart)
        case .weekend:
            // Saturday of the current Monday-first week (offset +5 from Monday).
            if let week = calendar.dateInterval(of: .weekOfYear, for: todayStart) {
                return calendar.date(byAdding: .day, value: 5, to: week.start)
            }
            return nil
        case .nextMonday:
            if let week = calendar.dateInterval(of: .weekOfYear, for: todayStart) {
                return week.end
            }
            return calendar.date(byAdding: .day, value: 7, to: todayStart)
        case .plus3Days:
            return calendar.date(byAdding: .day, value: 3, to: base)
        case .plus1Week:
            return calendar.date(byAdding: .day, value: 7, to: base)
        case .clear:
            return nil
        }
    }

    static func choices(
        for item: PlanItem,
        today: Date,
        calendar: Calendar = PlanPolicy.calendar
    ) -> [QuickRescheduleChoice] {
        QuickRescheduleOption.allCases.map { option in
            if item.scheduleParts != nil {
                return QuickRescheduleChoice(option: option, targetDay: nil, disabled: true,
                                            reason: PlanArchivePolicy.editParts.message)
            }
            if option == .clear {
                if item.localRepeat != nil {
                    return QuickRescheduleChoice(option: option, targetDay: nil, disabled: true,
                                                 reason: LocalRepeatPolicy.needsDate)
                }
                let disabled = item.planned == nil
                return QuickRescheduleChoice(option: option, targetDay: nil, disabled: disabled,
                                             reason: disabled ? "当前未排期" : nil)
            }
            let target = targetDate(for: option, item: item, today: today, calendar: calendar)
            if let target, PlanDeadline.conflicts(day: target, due: item.due) {
                return QuickRescheduleChoice(option: option, targetDay: target, disabled: true, reason: "晚于截止日")
            }
            return QuickRescheduleChoice(option: option, targetDay: target, disabled: target == nil, reason: nil)
        }
    }
}

struct QuickRescheduleMenuContent: View {
    let item: PlanItem
    let today: Date
    let onSelect: (Date?, String) -> Void

    var body: some View {
        let items = QuickRescheduleModel.choices(for: item, today: today)
        ForEach(items) { choice in
            if choice.option == .clear { Divider() }
            Button {
                let label = choice.option == .clear ? "清除排期" : "快速改期（\(choice.option.rawValue)）"
                onSelect(choice.targetDay, label)
            } label: {
                if let reason = choice.reason {
                    Text("\(choice.option.rawValue)（\(reason)）")
                } else if let date = choice.targetDay {
                    Text("\(choice.option.rawValue)  \(date.formatted(Desktop.dateFormat))")
                } else {
                    Text(choice.option.rawValue)
                }
            }
            .disabled(choice.disabled)
        }
    }
}
