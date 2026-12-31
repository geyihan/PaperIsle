import SwiftUI
import OSLog
import IsleCore

struct TaskBoardToolbar: View {
    @Binding var period: TaskBoardPeriod
    let summary: TaskBoardPeriod.Summary?
    @Binding var showDone: Bool
    var doingTitle: String = TaskBoardLane.doing.name

    private enum UI {
        static let scope = "看板周期", today = "今天", all = "全部"
        static let previous = "上一时段", next = "下一时段"
        static let left = "chevron.left", right = "chevron.right"
        static let previousStep = -1, nextStep = 1
        static let actual = "实际投入", shortActual = "投入", loading = "—"
        static let actualHelp = "只计本期内的实际记录，含上级任务自身的投入和其他日期完成的任务。切换快捷筛选或隐藏完成列不改变投入。"

        static let reserved = Set(([all, today] + TaskBoardPeriod.Subset.allCases
            .filter { $0 != .doing }.map(\.rawValue)).map(Organization.key))

        static func lane(_ name: String) -> String {
            reserved.contains(Organization.key(name)) ? "「\(name)」列" : name
        }

        static func hint(_ subset: TaskBoardPeriod.Subset, lane: String) -> String {
            switch subset {
            case .period: "当前周期内有排期、到期或投入的未完成任务，以及本期完成的任务（不含无日期任务）。分段任务只计一次。"
            case .doing: "本期在「\(lane)」列的任务，包含手动移入的任务。"
            case .done: "按实际完成日期显示本期完成的任务。"
            case .overdue: "本期以前已过最后排期或截止日期、仍未完成的任务。"
            case .unscheduled: "所有未安排日期的未完成任务，不限当前周期。"
            }
        }
    }

    var body: some View {
        GeometryReader { area in
            // Keep one set of controls and one accessibility tree. Only an
            // unusually narrow pane or very large counts need to scroll.
            ScrollView(.horizontal, showsIndicators: false) {
                row(width: area.size.width).frame(minWidth: area.size.width)
            }
        }
        .frame(height: PlannerLayout.stripHeight)
        .onChange(of: showDone) { _, visible in
            if !visible && period.subset == .done { period.subset = .period }
        }
    }

    func row(width: CGFloat) -> some View {
        let compact = width < PlannerLayout.dayRailThreshold
        let spacing = compact ? MistLayout.compact : MistLayout.gap
        return HStack(spacing: spacing) {
            Picker(UI.scope, selection: Binding(get: { period.unit }, set: { navigate(unit: $0, focus: period.focus) })) {
                ForEach(TaskBoardPeriod.Unit.allCases) { Text($0.rawValue).tag($0) }
            }
            .navigationSegments().fixedSize()
            step(UI.previousStep, icon: UI.left, label: UI.previous)
            Text(compact ? shortTitle : period.title)
                .font(.callout.weight(.medium)).monospacedDigit().fixedSize()
                .help(period.title).accessibilityLabel(period.title)
            step(UI.nextStep, icon: UI.right, label: UI.next)
            Button {
                navigate(unit: period.unit, focus: PlanPolicy.calendar.startOfDay(for: .now))
            } label: { Text(UI.today).navigationTarget() }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
            Divider().frame(height: PlannerLayout.Plain.compactTitle).padding(.horizontal, spacing)
            ForEach(TaskBoardPeriod.Subset.allCases) { subset in
                shortcut(subset, compact: compact)
            }
            Spacer(minLength: MistLayout.gap)
            let duration = summary.map { PlanWorkFormat.duration($0.actualSeconds) } ?? UI.loading
            HStack(spacing: MistLayout.verticalInset) {
                Text(compact ? UI.shortActual : UI.actual).foregroundStyle(Ink.secondary)
                Text(duration).monospacedDigit().fontWeight(.medium)
            }.font(.callout).fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityLabel(UI.actual).accessibilityValue(duration)
                .help(UI.actualHelp)
        }.frame(height: PlannerLayout.stripHeight)
    }

    private var shortTitle: String {
        let calendar = PlanPolicy.calendar
        func date(_ value: Date, year: Bool) -> String {
            let components: [Calendar.Component] = year ? [.year, .month, .day] : [.month, .day]
            return components.map { String(calendar.component($0, from: value)) }
                .joined(separator: PlannerLayout.dateSeparator)
        }
        guard period.interval.duration > .zero else { return period.title }
        switch period.unit {
        case .month: return period.title
        case .day: return date(period.focus, year: true)
        case .week:
            let start = period.interval.start
            guard let last = calendar.date(byAdding: .day, value: PlannerLayout.previousDay, to: period.interval.end)
            else { return period.title }
            let cross = !calendar.isDate(start, equalTo: last, toGranularity: .year)
            return date(start, year: true) + PlannerLayout.rangeSeparator + date(last, year: cross)
        }
    }

    private func step(_ delta: Int, icon: String, label: String) -> some View {
        let target = period.shifting(delta)
        return IconButton(icon, label) {
            if let target { navigate(unit: period.unit, focus: target) }
        }.disabled(target == nil)
    }

    func navigate(unit: TaskBoardPeriod.Unit, focus: Date) {
        let subset: TaskBoardPeriod.Subset = period.subset == .unscheduled ? .period : period.subset
        let next = TaskBoardPeriod(unit: unit, focus: focus, subset: subset)
        guard (try? next.validate()) != nil, next != period else { return }
        period = next
        PlanArchivePolicy.log.debug("Board period changed to \(unit.rawValue, privacy: .public)")
    }

    func select(_ subset: TaskBoardPeriod.Subset) {
        let next: TaskBoardPeriod.Subset = period.subset == subset ? .period : subset
        if next == .done { showDone = true }
        period.subset = next
        PlanArchivePolicy.log.debug("Board filter changed to \(next.rawValue, privacy: .public)")
    }

    func title(for subset: TaskBoardPeriod.Subset) -> String {
        switch subset {
        case .period: UI.all
        case .doing: UI.lane(doingTitle)
        case .done, .overdue, .unscheduled: subset.rawValue
        }
    }

    func hint(for subset: TaskBoardPeriod.Subset) -> String {
        UI.hint(subset, lane: doingTitle)
    }

    private func shortcut(_ subset: TaskBoardPeriod.Subset, compact: Bool) -> some View {
        let selected = subset == period.subset
        let label = title(for: subset)
        let count = summary.map { String($0.count(for: subset)) } ?? UI.loading
        return Button { select(subset) } label: {
            HStack(spacing: MistLayout.verticalInset) {
                Text(verbatim: label).font(compact ? .callout : .body)
                    .lineLimit(TaskBoardUI.single).truncationMode(.middle)
                    .frame(maxWidth: subset == .doing ? PlannerLayout.pillLabelWidth : nil)
                Text(count).font(.caption.monospacedDigit())
                    .foregroundStyle(selected ? Ink.sheet : Ink.secondary)
            }
            .fixedSize()
            .padding(.horizontal, compact ? MistLayout.buttonInset : MistLayout.interval)
            .frame(height: ControlLayout.height)
            .foregroundStyle(selected ? Ink.sheet : Ink.primary)
            .background(selected ? Ink.primary : Ink.sheet, in: Capsule())
            .overlay { Capsule().strokeBorder(selected ? Ink.primary : Ink.edge, lineWidth: MistLayout.separator) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(count)
        .accessibilityHint(hint(for: subset))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(hint(for: subset))
    }
}

private extension TaskBoardPeriod.Summary {
    func count(for subset: TaskBoardPeriod.Subset) -> Int {
        switch subset {
        case .period: total
        case .doing: doing
        case .done: done
        case .overdue: overdue
        case .unscheduled: unscheduled
        }
    }
}
