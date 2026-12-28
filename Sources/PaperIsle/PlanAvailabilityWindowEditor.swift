import SwiftUI

/// Edit one weekday at a time in the existing capacity draft. A missing key
/// always follows changes to the default interval, even after reopening.
struct PlanAvailabilityWindowEditor: View {
    private typealias Window = PlanAvailabilityWindow
    private enum Mode: String, CaseIterable {
        case inherited = "沿用默认", custom = "自定义", unavailable = "不排期"
    }

    private enum UI {
        static let defaultWindow = "默认时段", adjust = "按星期调整"
        static let defaultLabel = "默认", unavailable = "休息"
        static let add = "添加时段", remove = "移除时段", removeIcon = "minus.circle"
        static let addHint = "每天最多 \(Window.maxPerDay) 段，添加后可调整起止时刻。"
        static let start = "开始", end = "结束"
        static let windowHint = "所有项目共用这些时段。日历占用只扣时段内的部分。"
        static let legacyHint = "调整时段后，所有项目只扣减时段内的日历占用。"
        static let secondsPerMinute: TimeInterval = 60
        static let firstRow = 1
        static func count(_ count: Int) -> String { "\(count) 段" }
        static func row(_ index: Int) -> String { "第 \(index + firstRow) 段" }
        static func weekday(_ day: Int) -> String {
            let index = day - Window.weekdays.lowerBound
            let labels = PlanCalendarLayout.weekDays
            return labels.indices.contains(index) ? labels[index] : PlanCalendarLayout.valueMissing
        }
    }

    @Binding var settings: PlanCapacitySettings
    @UIState private var selected: Int

    init(settings: Binding<PlanCapacitySettings>) {
        _settings = settings
        let overrides = settings.wrappedValue.availabilityWindows
        let first = Window.mondayFirst.first { overrides?[$0] != nil } ?? PlanPolicy.monday
        _selected = SwiftUI.State(initialValue: first)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.defaultWindow).frame(width: PlannerLayout.filterWidth, alignment: .leading)
                clocks($settings.defaultAvailabilityWindow, label: UI.defaultWindow)
            }
            HStack(spacing: MistLayout.compact) {
                ForEach(Window.mondayFirst, id: \.self) { day in
                    weekdayButton(day)
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel(UI.adjust)
            controls(for: selected).id(selected)
            Text(settings.availabilityWindows == nil ? UI.legacyHint : UI.windowHint)
                .font(.caption).foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func weekdayButton(_ key: Int) -> some View {
        let active = selected == key
        let count = settings.availabilityWindows?[key]?.count
        let status = count.map { $0 == .zero ? UI.unavailable : UI.count($0) } ?? UI.defaultLabel
        return Button { selected = key } label: {
            VStack(spacing: MistLayout.compact) {
                Text(UI.weekday(key)).fontWeight(.medium)
                Text(status).font(.caption2)
                    .foregroundStyle(active ? Ink.accent : Ink.secondary)
            }
            .padding(.vertical, MistLayout.buttonInset)
            .frame(maxWidth: .infinity)
            .background(active ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func controls(for key: Int) -> some View {
        let rows = settings.availabilityWindows?[key] ?? []
        let next = Window.suggestion(among: rows, minutes: settings.defaultBlockMinutes)
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.weekday(key)).fontWeight(.medium)
                Picker(UI.adjust, selection: mode(for: key)) {
                    ForEach(Mode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: MistLayout.gap)
                if !rows.isEmpty {
                    Button(UI.add) {
                        guard let current = settings.availabilityWindows?[key], !current.isEmpty,
                              let proposed = Window.suggestion(among: current, minutes: settings.defaultBlockMinutes)
                        else { return }
                        set(current + [proposed], for: key)
                    }
                    .disabled(next == nil).help(UI.addHint)
                }
            }
            ForEach(rows.indices, id: \.self) { index in
                HStack {
                    let label = UI.row(index)
                    Text(label).frame(width: PlannerLayout.filterWidth, alignment: .leading)
                    clocks(row(at: index, for: key, snapshot: rows), label: UI.weekday(key) + label)
                    Spacer(minLength: MistLayout.gap)
                    if rows.count > UI.firstRow {
                        IconButton(UI.removeIcon, UI.remove + label) {
                            guard var remaining = settings.availabilityWindows?[key],
                                  remaining.count == rows.count, remaining.indices.contains(index) else { return }
                            remaining.remove(at: index)
                            set(remaining, for: key)
                        }
                    }
                }
            }
        }
    }

    private func mode(for key: Int) -> Binding<Mode> {
        Binding(get: {
            guard let windows = settings.availabilityWindows?[key] else { return .inherited }
            return windows.isEmpty ? .unavailable : .custom
        }, set: { mode in
            switch mode {
            case .inherited: set(nil, for: key)
            case .custom:
                guard settings.availabilityWindows?[key]?.isEmpty != false else { return }
                set([settings.defaultAvailabilityWindow], for: key)
            case .unavailable: set([], for: key)
            }
        })
    }

    private func set(_ windows: [Window]?, for key: Int) {
        guard key == selected, Window.weekdays.contains(key) else { return }
        var changes = settings.availabilityWindows ?? [:]
        guard changes[key] != windows else { return }
        changes[key] = windows
        settings.availabilityWindows = changes
    }

    // Keep row identity stable while a time field is edited. Sorting before
    // save could redirect the next minute edit to a different interval.
    private func row(at index: Int, for key: Int, snapshot: [Window]) -> Binding<Window> {
        Binding(get: {
            guard let rows = settings.availabilityWindows?[key], rows.count == snapshot.count
            else { return snapshot[index] }
            return rows[index]
        }, set: { window in
            guard var rows = settings.availabilityWindows?[key], rows.count == snapshot.count else { return }
            rows[index] = window
            set(rows, for: key)
        })
    }

    @ViewBuilder private func clocks(_ window: Binding<Window>, label: String) -> some View {
        clock(window.start, label: label + UI.start)
        Text(PlannerLayout.rangeSeparator).foregroundStyle(Ink.secondary)
        clock(window.end, label: label + UI.end)
    }

    // DatePicker needs an instant. A fixed UTC reference day keeps this
    // recurring wall-clock field independent of today's date and DST.
    private func clock(_ value: Binding<PlanClock>, label: String) -> some View {
        let instant = Binding<Date>(get: {
            let clock = value.wrappedValue
            let minutes = (try? clock.validate()) != nil ? clock.totalMinutes : .zero
            return Date(timeIntervalSinceReferenceDate: TimeInterval(minutes) * UI.secondsPerMinute)
        }, set: { date in
            if let clock = PlanClock(date: date, in: .gmt) { value.wrappedValue = clock }
        })
        return DatePicker(label, selection: instant, displayedComponents: .hourAndMinute)
            .environment(\.timeZone, .gmt).labelsHidden().fixedSize()
    }

    static func issue(in settings: PlanCapacitySettings) -> String? {
        var label = UI.defaultWindow
        do {
            _ = try Window.ordered([settings.defaultAvailabilityWindow])
            for key in Window.mondayFirst {
                guard let windows = settings.availabilityWindows?[key] else { continue }
                label = UI.weekday(key)
                _ = try Window.ordered(windows)
            }
            return nil
        } catch {
            return label + PlanCalendarLayout.separator + error.localizedDescription
        }
    }
}
