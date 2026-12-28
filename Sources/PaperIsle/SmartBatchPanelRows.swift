import SwiftUI
import IsleCore

struct SmartBatchCapacity: View {
    private enum UI {
        static let heading = "每日容量"
        static let help = "已排用量 · 调整前 → 调整后，未估时任务已按默认时长预留。"
        static let off = "不排期", remaining = "余 ", overload = "超出 "
        static let skipped = "跳过周末"
        static let scale: CGFloat = 0.78
        static let arrow = " → "
        static let columns = Array(repeating: GridItem(.flexible(), spacing: MistLayout.gap), count: PlanPolicy.weekDays)
        static func count(_ value: Int) -> String { "\(value) 项" }
        static func reserved(_ value: Int) -> String { "已含 \(value) 项默认预留" }
        static func calendar(_ minutes: Int) -> String { "日历占用 " + PlanTimeModel.formatMinutes(minutes) }
    }

    let days: [SmartBatchPlan.Day]
    let includeWeekends: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.heading).fontWeight(.semibold)
                Text(UI.help).foregroundStyle(Ink.secondary)
            }
            LazyVGrid(columns: UI.columns, spacing: MistLayout.gap) {
                ForEach(days) { day in
                    cell(day)
                }
            }
        }
        .font(.caption)
    }

    private func cell(_ day: SmartBatchPlan.Day) -> some View {
        let after = day.after
        let skipped = !includeWeekends && PlanPolicy.calendar.isDateInWeekend(day.date)
        let change = used(day.before) + UI.arrow + used(after)
        let tone = after.isOverloaded ? PlanCalendarLayout.amber : (after != day.before ? Ink.accent : Ink.secondary)
        let date = day.date.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
        return VStack(spacing: MistLayout.compact) {
            Text(verbatim: PlanCalendarLayout.weekday(day.date) + " " + date)
            Text(verbatim: change).fontWeight(.medium)
            Text(verbatim: skipped ? UI.skipped : remainder(after))
        }
        .monospacedDigit().foregroundStyle(tone)
        .lineLimit(PlanCalendarLayout.secondaryLines).minimumScaleFactor(UI.scale)
        .frame(maxWidth: .infinity)
        .padding(.vertical, MistLayout.verticalInset)
        .background(after == day.before ? Ink.paper : Ink.selected, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .help(description(day))
    }

    private func description(_ day: SmartBatchPlan.Day) -> String {
        let after = day.after
        var parts = [used(day.before) + UI.arrow + used(after), remainder(after)]
        if after.meetingMinutes > .zero { parts.append(UI.calendar(after.meetingMinutes)) }
        if after.unestimatedCount > .zero { parts.append(UI.reserved(after.unestimatedCount)) }
        return parts.joined(separator: PlanCalendarLayout.separator)
    }

    private func used(_ summary: DayCapacitySummary) -> String {
        summary.mode == .count ? UI.count(summary.scheduledCount) : PlanTimeModel.formatMinutes(summary.scheduledMinutes)
    }

    private func remainder(_ summary: DayCapacitySummary) -> String {
        let counting = summary.mode == .count
        let capacity = counting ? summary.dailyCountLimit : summary.availableMinutes
        let amount = counting ? summary.scheduledCount : summary.scheduledMinutes
        if capacity == .zero, amount == .zero { return UI.off }
        let difference = abs(capacity - amount)
        return (amount > capacity ? UI.overload : UI.remaining) +
            (counting ? UI.count(difference) : PlanTimeModel.formatMinutes(difference))
    }
}

struct SmartBatchTaskRow: View {
    private enum UI {
        static let edit = "本次时长", restore = "恢复", unit = "分钟"
        static let noDate = "未排期", estimate = "估时 ", spent = "已用 ", defaultTime = "默认 "
        static let hint = "只设本次排期时长。可按估时减去已用整分钟预填，确认后不修改原估时。"
        static let invalid = "请输入有效时长"
        static let separator = PlanCalendarLayout.separator
        static let inputLimit = String(PlanCapacitySettings.estimatedRange.upperBound).count + 1
        static let slotWidth: CGFloat = 235
        static let arrow = "arrow.right"
        static let endOfDay = "24:00"
        static func checked(_ title: String) -> String { "安排「\(title)」" }
        static func minutes(_ title: String) -> String { "「\(title)」本次时长，单位分钟" }
    }

    let item: PlanItem
    let row: SmartBatchPlan.Row?
    @Binding var draft: SmartBatchPanelDraft
    let catalog: OmniCatalog?
    let settings: PlanCapacitySettings

    private var selected: Bool { draft.selected.contains(item.id) }
    private var available: Bool { selected || draft.selected.count < SmartBatchRequest.maximumCount }

    var body: some View {
        HStack(alignment: .top, spacing: MistLayout.interval) {
            Toggle(isOn: Binding(get: { selected }, set: { draft.select(item.id, checked: $0) })) {
                Text(verbatim: UI.checked(item.title))
            }
            .toggleStyle(.checkbox).labelsHidden().disabled(!available)
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                Text(verbatim: item.title).font(.callout.weight(.medium))
                    .lineLimit(PlanCalendarLayout.projectLines).help(item.title)
                Text(verbatim: detail).foregroundStyle(Ink.secondary)
                    .lineLimit(PlanCalendarLayout.projectLines).help(detail)
                if selected, item.origin != .omniFocus {
                    editor
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let row, selected {
                if let reason = row.reason {
                    Text(verbatim: reason)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(PlanCalendarLayout.amber)
                        .frame(width: UI.slotWidth, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                        ForEach(row.slots, id: \.start) { slot in
                            Label(time(slot), systemImage: UI.arrow)
                                .monospacedDigit().foregroundStyle(Ink.accent)
                        }
                    }
                    .frame(width: UI.slotWidth, alignment: .leading)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, MistLayout.interval)
        .padding(.vertical, MistLayout.verticalInset)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var detail: String {
        var notes = [item.origin.label]
        if let date = item.planned {
            let clock = DayTimelineLayout.resolvedClock(for: item, on: date, catalog: catalog)
            notes.append(date.formatted(.dateTime.month().day()) + (clock.map { " " + $0.label } ?? ""))
        } else { notes.append(UI.noDate) }
        if let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
            notes.append(UI.estimate + PlanTimeModel.formatMinutes(estimate))
        } else if row?.usedDefault == true {
            notes.append(UI.defaultTime + PlanTimeModel.formatMinutes(settings.defaultBlockMinutes))
        }
        if item.actualSeconds > .zero { notes.append(UI.spent + PlanWorkFormat.duration(item.actualSeconds)) }
        return notes.joined(separator: UI.separator)
    }

    @ViewBuilder private var editor: some View {
        if let text = draft.durations[item.id] {
            HStack(spacing: MistLayout.gap) {
                Text(UI.edit)
                TextField(UI.unit, text: Binding(
                    get: { draft.durations[item.id] ?? "" },
                    set: { draft.durations[item.id] = String($0.prefix(UI.inputLimit)) }
                ))
                .accessibilityLabel(UI.minutes(item.title))
                .frame(width: PlannerLayout.fieldWidth)
                Text(UI.unit)
                Button(UI.restore) { draft.durations.removeValue(forKey: item.id) }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                if SmartBatchPanelDraft.minutes(text, for: item) == nil {
                    Text(UI.invalid).foregroundStyle(PlanCalendarLayout.amber)
                }
            }
        } else {
            Button(UI.edit) {
                let suggestion = SmartBatchPanelDraft.suggestion(for: item, fallback: settings.defaultBlockMinutes)
                draft.durations[item.id] = String(suggestion)
            }
            .buttonStyle(.plain).foregroundStyle(Ink.accent).help(UI.hint)
        }
    }

    private func time(_ slot: DateInterval) -> String {
        let date = slot.start.formatted(.dateTime.month().day().weekday())
        let start = slot.start.formatted(date: .omitted, time: .shortened)
        let end = PlanPolicy.calendar.isDate(slot.start, inSameDayAs: slot.end)
            ? slot.end.formatted(date: .omitted, time: .shortened) : UI.endOfDay
        return date + " " + start + PlannerLayout.rangeSeparator + end
    }
}
