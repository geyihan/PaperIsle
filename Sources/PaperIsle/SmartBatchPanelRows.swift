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

extension SmartBatchPanelDraft {
    /// A whole-task move replaces the original slot. Only an append keeps
    /// future reservations, so only an append deducts them from the limit.
    static func entryLimit(for item: PlanItem, remainder: PlanRemainder) -> Int? {
        item.scheduleParts == nil ? remainder.remainingMinutes : remainder.gapMinutes
    }
}

struct SmartBatchTaskRow: View {
    private enum UI {
        static let remaining = "仍需投入", gap = "本次补排 ", leftover = "安排后待补 "
        static let remote = "已有投入。勾选后按整项估时改期，保留实际用时。"
        static let repeating = "本机重复任务按完整估时连续排期，保留已用时间。未估时按默认时长安排。"
        static let explicit = "勾选后核对本次安排"
        static let replace = "改到下周会替换原时段。"
        static let existing = "保留原有分段及实际用时"
        static let minuteHelp = "含未来已排，系统只安排差额"
        static let edit = "本次安排", restore = "恢复", unit = "分钟"
        static let netHelp = "只填本次新增分钟，不含未来已排。"
        static let noDate = "未排期", estimate = "估时 ", spent = "已用 ", defaultTime = "默认 "
        static let hint = "只设本次排期时长。可按估时减去已用整分钟预填，确认后不修改原估时。"
        static let details = "打开详情，调整估时、暂缓或取消任务"
        static let invalid = "请输入有效时长"
        static let separator = PlanCalendarLayout.separator
        static let inputLimit = String(PlanCapacitySettings.estimatedRange.upperBound).count + 1
        static let slotWidth: CGFloat = 235
        static let arrow = "arrow.right"
        static let endOfDay = "24:00"
        static func checked(_ title: String) -> String { "安排「\(title)」" }
        static func minutes(_ title: String, _ field: String) -> String { "「\(title)」\(field)，单位分钟" }
    }

    let input: SmartBatchInput
    var inspect: ((PlanItem) -> Void)? = nil
    let item: PlanItem
    let row: SmartBatchPlan.Row?
    @Binding var draft: SmartBatchPanelDraft
    let catalog: OmniCatalog?
    let settings: PlanCapacitySettings

    private var selected: Bool { draft.selected.contains(item.id) }
    private var available: Bool { selected || draft.selected.count < SmartBatchRequest.maximumCount }
    private var projection: PlanRemainder? {
        if let first = item.scheduleParts?.first, !first.uses(input.zone) { return nil }
        return try? PlanRemainder(item: item, now: input.reference, catalog: catalog, settings: settings)
    }

    var body: some View {
        let exclusion = input.exclusion(item)
        let effort = projection
        let detail = detail(showTime: effort == nil)
        HStack(alignment: .top, spacing: MistLayout.interval) {
            Toggle(isOn: Binding(get: { selected }, set: { draft.select(item.id, checked: $0) })) {
                Text(verbatim: UI.checked(item.title))
            }
            .toggleStyle(.checkbox).labelsHidden().disabled(!available || exclusion != nil)
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                if let inspect {
                    Button { inspect(item) } label: { title }.buttonStyle(.plain)
                        .foregroundStyle(Ink.accent).help(UI.details)
                } else {
                    title.help(item.title)
                }
                Text(verbatim: detail).foregroundStyle(Ink.secondary)
                    .lineLimit(PlanCalendarLayout.projectLines).help(detail)
                if let effort { PlanRemainderSummary(remainder: effort) }
                if exclusion == nil, input.source == .nextWeek, item.scheduleParts == nil,
                   let effort, effort.futureMinutes > .zero {
                    Text(UI.replace).foregroundStyle(Ink.secondary)
                }
                if let exclusion {
                    Text(exclusion).foregroundStyle(Ink.secondary)
                } else if item.localRepeat != nil {
                    Text(UI.repeating).foregroundStyle(Ink.secondary)
                } else if input.usesRemainder, item.origin == .omniFocus, item.actualSeconds > .zero {
                    Text(UI.remote).foregroundStyle(PlanCalendarLayout.amber)
                } else if selected, item.origin != .omniFocus {
                    editor(effort)
                } else if !selected, input.usesRemainder, !input.initialSelection(item) {
                    Text(UI.explicit).foregroundStyle(Ink.secondary)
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

    private var title: some View {
        Text(verbatim: item.title).font(.callout.weight(.medium))
            .lineLimit(PlanCalendarLayout.projectLines)
    }

    private func detail(showTime: Bool) -> String {
        var notes = [item.origin.label]
        if let date = item.planned {
            let clock = DayTimelineLayout.resolvedClock(for: item, on: date, catalog: catalog)
            notes.append(date.formatted(.dateTime.month().day()) + (clock.map { " " + $0.label } ?? ""))
        } else { notes.append(UI.noDate) }
        if showTime, let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
            notes.append(UI.estimate + PlanTimeModel.formatMinutes(estimate))
        } else if row?.usedDefault == true {
            notes.append(UI.defaultTime + PlanTimeModel.formatMinutes(settings.defaultBlockMinutes))
        }
        if showTime, item.actualSeconds > .zero { notes.append(UI.spent + PlanWorkFormat.duration(item.actualSeconds)) }
        return notes.joined(separator: UI.separator)
    }

    @ViewBuilder private func editor(_ remainder: PlanRemainder?) -> some View {
        let needsConfirmation = input.usesRemainder && remainder != nil &&
            (item.scheduleParts != nil || item.actualSeconds > .zero || input.confirmsRemaining)
        let split = item.scheduleParts != nil
        let net = split && remainder?.gapMinutes != nil
        let field = split && !net ? UI.remaining : UI.edit
        let custom = net ? draft.reservations[item.id] : draft.durations[item.id]
        let limit = remainder.flatMap { SmartBatchPanelDraft.entryLimit(for: item, remainder: $0) }
        let suggested = limit.flatMap { $0 > .zero ? String($0) : nil } ?? ""
        if custom != nil || needsConfirmation {
            let text = custom ?? suggested
            let value = SmartBatchPanelDraft.minutes(text, for: item, allowingParts: input.usesRemainder)
            HStack(spacing: MistLayout.gap) {
                Text(field).help(net ? UI.netHelp : (split ? UI.minuteHelp : UI.hint))
                TextField(UI.unit, text: Binding(
                    get: { (net ? draft.reservations[item.id] : draft.durations[item.id]) ?? suggested },
                    set: { newValue in
                        let bounded = String(newValue.prefix(UI.inputLimit))
                        if net { draft.reservations[item.id] = bounded }
                        else { draft.durations[item.id] = bounded }
                    }
                ))
                .accessibilityLabel(UI.minutes(item.title, field))
                .frame(width: PlannerLayout.fieldWidth)
                Text(UI.unit)
                if custom != nil {
                    Button(UI.restore) {
                        draft.reservations.removeValue(forKey: item.id)
                        draft.durations.removeValue(forKey: item.id)
                    }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
                feedback(value: value, limit: limit, retained: split && !net ? remainder?.futureMinutes : nil)
            }
            if split && !net { Text(UI.minuteHelp).foregroundStyle(Ink.secondary) }
        } else {
            Button(UI.edit) {
                let suggestion = SmartBatchPanelDraft.suggestion(for: item, fallback: settings.defaultBlockMinutes)
                draft.durations[item.id] = String(suggestion)
            }
            .buttonStyle(.plain).foregroundStyle(Ink.accent).help(UI.hint)
        }
    }

    @ViewBuilder private func feedback(value: Int?, limit: Int?, retained: Int?) -> some View {
        if let value {
            if let retained {
                if value > retained {
                    Text(UI.gap + PlanTimeModel.formatMinutes(value - retained))
                        .monospacedDigit().foregroundStyle(Ink.accent).help(UI.existing)
                } else {
                    Text(UI.invalid).foregroundStyle(PlanCalendarLayout.amber)
                }
            } else if input.usesRemainder, let limit {
                if value > limit {
                    Text(UI.invalid).foregroundStyle(PlanCalendarLayout.amber)
                } else if value < limit {
                    Text(UI.leftover + PlanTimeModel.formatMinutes(limit - value))
                        .monospacedDigit().foregroundStyle(Ink.accent)
                }
            }
        } else {
            Text(UI.invalid).foregroundStyle(PlanCalendarLayout.amber)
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
