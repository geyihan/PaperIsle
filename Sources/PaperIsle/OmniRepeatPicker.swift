import SwiftUI

private enum OmniRepeatUI {
    static let width: CGFloat = 396, labelWidth: CGFloat = 62, summaryLines = 2
    static let icon = "repeat", indicator = "chevron.up.chevron.down"
    static let title = "重复规则", none = "不重复", remove = "移除重复", apply = "应用"
    static let schedule = "方式", frequency = "周期", interval = "间隔", anchor = "基准", first = "首次时间"
    static let skip = "自动跳过已错过的日期", weekdays = "星期", workdays = "工作日"
    static let workweek: Set<OmniRepeatRule.Weekday> = [.mo, .tu, .we, .th, .fr]
    static let completed = "已完成的任务不能设置重复规则"
    static let history = "历史实例只供查看"
    static let external = "保留原规则，请在 OmniFocus 中调整"
    static let unavailable = "请刷新 OmniFocus 后再设置重复规则"
    static let inherited = "跟随上级重复"
    static let pendingRemoval = "将移除重复"
    static let pendingInherited = "将移除独立规则，跟随上级重复"
    static let nested = "上级任务已重复。这里可移除独立规则，或返回编辑器先更换父任务。"
    static let every = "每", after = "间隔"
    static let fallback = "未选星期时，按首次时间所在的星期重复。"
    static let periodic = "按首次时间固定重复，日期不会随完成时间移动。"
    static let relative = "从每次完成时间起计算下一次。"
    static let keepDate = "移除规则后保留计划和截止时间"
}

struct OmniRepeatPicker: View {
    private typealias UI = OmniRepeatUI
    @Binding var values: OmniTaskValues
    let editable: Bool
    let repeating: Bool
    let historical: Bool
    let inherited: Bool
    let repeatingChild: Bool
    let changed: Bool
    @UIState private var choosing = false

    private var title: String {
        if let rule = values.recurrence { return rule.summary }
        if historical { return UI.history }
        if values.completed { return UI.completed }
        if changed { return inherited ? UI.pendingInherited : UI.pendingRemoval }
        if inherited { return UI.inherited }
        if repeatingChild { return OmniWritePolicy.repeatingChild.message }
        if !editable { return repeating ? UI.external : UI.unavailable }
        return UI.none
    }

    var body: some View {
        let restriction = repeatingChild ? OmniWritePolicy.repeatingChild.message : (inherited ? UI.nested : nil)
        let locked = !editable || historical || values.completed || (restriction != nil && values.recurrence == nil)
        Button { choosing = true } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.icon).foregroundStyle(Ink.secondary)
                Text(verbatim: title).lineLimit(UI.summaryLines).multilineTextAlignment(.leading)
                    .foregroundStyle(values.recurrence == nil ? Ink.secondary : Ink.primary)
                Spacer(minLength: MistLayout.gap)
                if !locked { Image(systemName: UI.indicator).font(.caption).foregroundStyle(Ink.secondary) }
            }
            .padding(.horizontal, MistLayout.interval).frame(minHeight: TaskPanelLayout.rowHeight)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(locked).help(title)
        .accessibilityLabel(UI.title).accessibilityValue(title)
        .popover(isPresented: $choosing) {
            OmniRepeatPopover(values: values, restriction: restriction) { selection in
                if !locked, let selection { values = selection }
                choosing = false
            }
        }
    }
}

/// No schedule changes reach the editor until the user applies this draft.
/// Only the selected anchor can introduce or change a date.
private struct OmniRepeatPopover: View {
    private typealias UI = OmniRepeatUI
    private typealias Rule = OmniRepeatRule
    let values: OmniTaskValues
    let restriction: String?
    let close: (OmniTaskValues?) -> Void
    @UIState private var rule: Rule
    @UIState private var planned: Date
    @UIState private var due: Date
    @UIState private var issue: String?

    init(values: OmniTaskValues, restriction: String?, close: @escaping (OmniTaskValues?) -> Void) {
        self.values = values
        self.restriction = restriction
        self.close = close
        let anchor: Rule.Anchor = values.planned == nil && values.due != nil ? .due : .planned
        _rule = State(initialValue: values.recurrence ?? Rule(anchor: anchor))
        let now = PlannerLayout.calendar.dateInterval(of: .minute, for: .now)?.start ?? .now
        _planned = State(initialValue: values.planned ?? now)
        _due = State(initialValue: values.due ?? TaskPanelLayout.defaultDue)
    }

    private var schedule: Binding<Rule.Schedule> {
        Binding(get: { rule.schedule }, set: { next in
            rule.schedule = next
            if next == .afterCompletion {
                rule.weekdays.removeAll()
                rule.catchUp = false
            }
        })
    }

    private var frequency: Binding<Rule.Frequency> {
        Binding(get: { rule.frequency }, set: { next in
            rule.frequency = next
            if next != .weekly { rule.weekdays.removeAll() }
        })
    }

    private var weekly: Bool { rule.schedule == .regular && rule.frequency == .weekly }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                if values.recurrence != nil {
                    Button(UI.remove) {
                        var updated = values
                        updated.recurrence = nil
                        close(updated)
                    }.help(UI.keepDate)
                }
            }
            Divider()
            if let restriction {
                Text(restriction).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                controls
            }
            Divider()
            HStack {
                Text(issue ?? rule.summary).font(.callout).foregroundStyle(issue == nil ? Ink.secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: MistLayout.gap)
                Button(PlannerLayout.cancel) { close(nil) }.keyboardShortcut(.cancelAction)
                if restriction == nil { Button(UI.apply, action: apply).keyboardShortcut(.defaultAction) }
            }
        }
        .padding(PlannerLayout.margin).frame(width: UI.width)
        .background(Ink.paper).foregroundStyle(Ink.primary)
    }

    @ViewBuilder private var controls: some View {
        field(UI.schedule) {
            Picker(UI.schedule, selection: schedule) {
                ForEach(Rule.Schedule.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
        }
        field(UI.frequency) {
            Stepper(value: $rule.interval, in: Rule.intervals) {
                Text("\(rule.schedule == .regular ? UI.every : UI.after) \(rule.interval)").monospacedDigit()
            }.fixedSize().accessibilityLabel(UI.interval)
            Picker(UI.frequency, selection: frequency) {
                ForEach(Rule.Frequency.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if rule.schedule == .regular {
                Button(UI.workdays) {
                    rule.frequency = .weekly
                    rule.interval = Rule.intervals.lowerBound
                    rule.weekdays = UI.workweek
                }
            }
        }
        if weekly { weekdayButtons }
        field(UI.anchor) {
            Picker(UI.anchor, selection: $rule.anchor) {
                ForEach(Rule.Anchor.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
        }
        field(UI.first) {
            DatePicker(UI.first, selection: rule.anchor == .planned ? $planned : $due,
                       in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: [.date, .hourAndMinute])
                .labelsHidden().fixedSize()
        }
        if rule.schedule == .regular {
            Toggle(UI.skip, isOn: $rule.catchUp)
        }
        Text(weekly && rule.weekdays.isEmpty ? UI.fallback : (rule.schedule == .regular ? UI.periodic : UI.relative))
            .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var weekdayButtons: some View {
        field(UI.weekdays) {
            HStack(spacing: MistLayout.compact) {
                ForEach(Rule.Weekday.allCases) { day in
                    let active = rule.weekdays.contains(day)
                    Button {
                        if active { rule.weekdays.remove(day) } else { rule.weekdays.insert(day) }
                    } label: {
                        Text(day.label).font(.callout).foregroundStyle(active ? Ink.accent : Ink.secondary)
                            .frame(maxWidth: .infinity, minHeight: TaskPanelLayout.rowHeight)
                            .background(active ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: MistLayout.interval) {
            Text(title).frame(width: UI.labelWidth, alignment: .leading).foregroundStyle(Ink.secondary)
            content()
        }.frame(maxWidth: .infinity, minHeight: TaskPanelLayout.rowHeight, alignment: .leading)
    }

    private func apply() {
        var updated = values
        if rule.anchor == .planned { updated.planned = planned } else { updated.due = due }
        do {
            try rule.validate(planned: updated.planned, due: updated.due, completed: updated.completed)
            updated.recurrence = rule
            close(updated)
        } catch { issue = error.localizedDescription }
    }
}
