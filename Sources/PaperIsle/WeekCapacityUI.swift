import SwiftUI
import IsleCore

struct PlanCapacityPopover: View {
    @ObservedObject var store: PlanStore
    let close: () -> Void
    @UIState private var openingVersion: UUID
    @UIState private var draft: PlanCapacitySettings
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var wantsCalendar = CalendarBusyFeed.enabled
    @UIState private var asking = false
    @UIState private var calendars = [CalendarBusyFeed.Source]()
    @UIState private var selected = CalendarBusyFeed.selection

    private enum CalendarUI {
        static let height: CGFloat = 115
        static let defaultHex = "#3478BD"
        static let choose = "授权并选择日历"
        static let denied = "未获得日历读取权限。可在系统设置的隐私与安全性中允许。"
        static let required = "请选择至少一本可读的日历。"
    }

    private var calendarChoices: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Button(calendars.isEmpty ? CalendarUI.choose : "刷新日历列表") {
                asking = true
                Task { @MainActor in
                    defer { asking = false }
                    do {
                        guard try await CalendarBusyFeed.requestAccess() else {
                            error = CalendarUI.denied
                            calendars = []
                            return
                        }
                        calendars = CalendarBusyFeed.sources()
                        error = calendars.isEmpty ? CalendarUI.required : nil
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
            if !calendars.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(calendars) { source in
                            HStack {
                                Toggle(isOn: Binding(get: { selected[source.id] != nil }, set: { enabled in
                                    selected[source.id] = enabled ? CalendarUI.defaultHex : nil
                                })) { Text(verbatim: source.label).lineLimit(1) }
                                Spacer()
                                ColorPicker("日历颜色", selection: Binding(get: {
                                    selected[source.id].flatMap(PlaceRGB.init)?.color ?? Ink.accent
                                }, set: { color in
                                    if let value = PlaceRGB(color: color) { selected[source.id] = value.hex }
                                }), supportsOpacity: false)
                                .labelsHidden().disabled(selected[source.id] == nil)
                            }
                        }
                    }
                }.frame(maxHeight: CalendarUI.height)
            }
        }
        .onAppear { if CalendarBusyFeed.readable { calendars = CalendarBusyFeed.sources() } }
    }
    @UIState private var error: String?

    init(store: PlanStore, version: UUID? = nil, close: @escaping () -> Void) {
        self.store = store
        self.close = close
        _openingVersion = SwiftUI.State(initialValue: version ?? store.generation)
        _draft = SwiftUI.State(initialValue: store.preferences.effectiveCapacity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text("每日容量与工作时段").font(.headline)
                Spacer()
                Picker("负荷模式", selection: $draft.mode) {
                    ForEach(PlanCapacitySettings.Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .navigationSegments().fixedSize()
            }
            Divider()
            HStack {
                Text("每日可用时长").frame(width: 96, alignment: .leading)
                Stepper(value: $draft.dailyWorkMinutes, in: PlanCapacitySettings.workMinutesRange, step: 30) {
                    Text(PlanTimeModel.formatHours(draft.dailyWorkMinutes)).monospacedDigit()
                }
            }
            HStack {
                Text("每日项数上限").frame(width: 96, alignment: .leading)
                Stepper(value: $draft.dailyCountLimit, in: WorkloadPolicy.capacityRange) {
                    Text("\(draft.dailyCountLimit) 项").monospacedDigit()
                }
            }
            HStack {
                Text("工作时段").frame(width: 96, alignment: .leading)
                Picker("开始", selection: Binding(
                    get: { draft.workdayStart.hour },
                    set: { draft.workdayStart = PlanClock(hour: $0, minute: 0) }
                )) {
                    ForEach(0..<23, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(h) }
                }.labelsHidden().frame(width: 80)
                Text("–").foregroundStyle(Ink.secondary)
                Picker("结束", selection: Binding(
                    get: { draft.workdayEnd.hour },
                    set: { draft.workdayEnd = PlanClock(hour: $0, minute: 0) }
                )) {
                    ForEach(1..<24, id: \.self) { h in Text(String(format: "%02d:00", h)).tag(h) }
                }.labelsHidden().frame(width: 80)
            }
            HStack {
                Text("默认时间块").frame(width: 96, alignment: .leading)
                Picker("默认时间块", selection: $draft.defaultBlockMinutes) {
                    ForEach(PlanCapacitySettings.blockChoices, id: \.self) { m in
                        Text(PlanTimeModel.formatMinutes(m)).tag(m)
                    }
                }.labelsHidden().frame(width: 96)
            }
            Toggle("计入系统日历的忙碌时段", isOn: $wantsCalendar)
                .toggleStyle(.checkbox)
            Text("仅在本机读取时间，不修改日历。全天、空闲、取消和已拒绝的事件不扣减工时。")
                .font(.caption).foregroundStyle(Ink.secondary)
            if wantsCalendar { calendarChoices }
            Toggle("负荷统计包含推迟、阻塞或暂停项", isOn: $draft.includeUnavailableInWorkload)
                .toggleStyle(.checkbox)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            Divider()
            HStack {
                Button("恢复默认") {
                    draft = PlanCapacitySettings()
                    wantsCalendar = false
                    error = nil
                }
                Spacer()
                Button(PlannerLayout.cancel, action: close)
                Button("保存") {
                    do {
                        try store.checkRevision(openingVersion)
                        try draft.validate()
                        let valid = selected.filter { id, _ in calendars.contains { $0.id == id } }
                        guard !wantsCalendar || (CalendarBusyFeed.readable && !valid.isEmpty) else {
                            error = CalendarUI.required
                            return
                        }
                        var next = store.preferences
                        next.capacitySettings = draft == PlanCapacitySettings() ? nil : draft
                        if next != store.preferences { try store.configure(next) }
                        if wantsCalendar {
                            UserDefaults.standard.set(valid, forKey: CalendarBusyFeed.selectionKey)
                        }
                        includeCalendar = wantsCalendar
                        NotificationCenter.default.post(name: CalendarBusyFeed.refresh, object: nil)
                        close()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .mistPrimaryAction()
            }
        }
        .font(.callout)
        .padding(PlannerLayout.margin)
        .frame(width: 340)
        .background(Ink.sheet)
        .foregroundStyle(Ink.primary)
        .disabled(asking)
        .onChange(of: draft) { _, _ in error = nil }
    }
}

struct WeekOmniMoveSheet: View {
    let proposal: WeekDragProposal
    let canWriteRemote: Bool
    let onLocal: (String) -> Void
    let onRemote: () -> Void
    @UIState private var reason: String
    @Environment(\.dismiss) private var dismiss

    init(proposal: WeekDragProposal, canWriteRemote: Bool,
         onLocal: @escaping (String) -> Void, onRemote: @escaping () -> Void) {
        self.proposal = proposal
        self.canWriteRemote = canWriteRemote
        self.onLocal = onLocal
        self.onRemote = onRemote
        _reason = SwiftUI.State(initialValue: proposal.defaultReason)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("移动 OmniFocus 任务排期").font(.title3.weight(.semibold))
            Text(verbatim: proposal.item.title).font(.headline).lineLimit(2)
            HStack(spacing: MistLayout.gap) {
                Text(proposal.item.planned?.formatted(Desktop.dateFormat) ?? "未排期")
                    .foregroundStyle(Ink.secondary)
                Image(systemName: "arrow.right").foregroundStyle(Ink.secondary)
                Text(proposal.targetDay.formatted(Desktop.dateFormat))
                    .fontWeight(.medium).foregroundStyle(Ink.accent)
            }
            .font(.callout).monospacedDigit()
            TextField("本机改期原因（可选）", text: $reason)
                .textFieldStyle(.roundedBorder)
            Text("可仅更新纸屿本机排期，或打开核对面板将新计划日期写回 OmniFocus。")
                .font(.caption).foregroundStyle(Ink.secondary)
            Divider()
            HStack(spacing: MistLayout.gap) {
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("仅改本机") {
                    let text = reason.clean.isEmpty ? proposal.defaultReason : reason.clean
                    onLocal(text)
                }
                if canWriteRemote {
                    Button("写入 OmniFocus…", action: onRemote)
                        .mistPrimaryAction()
                }
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 400)
        .mistSheet().foregroundStyle(Ink.primary)
    }
}

struct DayOmniTimeBlockSheet: View {
    let proposal: DayTimelineTimeProposal
    let canWriteRemote: Bool
    let onLocal: () -> Void
    let onRemote: (Bool) -> Void
    @UIState private var syncDuration = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("调整 OmniFocus 时间块").font(.title3.weight(.semibold))
            Text(verbatim: proposal.item.title).font(.headline).lineLimit(2)
            HStack(spacing: MistLayout.gap) {
                Text(proposal.targetDay.formatted(Desktop.dateFormat)).fontWeight(.medium)
                if let clock = proposal.targetClock {
                    Text(clock.label).monospacedDigit().foregroundStyle(Ink.accent)
                } else {
                    Text("清除时刻（仅留计划日）").foregroundStyle(Ink.secondary)
                }
                if let est = proposal.targetEstimatedMinutes {
                    Text("· 预计 \(PlanTimeModel.formatMinutes(est))").foregroundStyle(Ink.secondary)
                }
            }
            .font(.callout)
            if canWriteRemote && proposal.targetEstimatedMinutes != nil {
                Toggle("写入 OmniFocus 时同步预计时长", isOn: $syncDuration)
                    .toggleStyle(.checkbox).font(.callout)
            }
            Text("仅更新本机时间块不会修改 OmniFocus；选择写回将打开核对面板并校验夏令时与截止时间。")
                .font(.caption).foregroundStyle(Ink.secondary)
            Divider()
            HStack(spacing: MistLayout.gap) {
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("仅更新本机时间块", action: onLocal)
                if canWriteRemote {
                    Button("写入 OmniFocus…") { onRemote(syncDuration) }
                        .mistPrimaryAction()
                }
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 420)
        .mistSheet().foregroundStyle(Ink.primary)
    }
}

struct WeekQuickMoveToast: View {
    let message: String
    let canEditReason: Bool
    let onUndo: () -> Void
    let onUpdateReason: (String) -> Void
    let onDismiss: () -> Void
    @UIState private var editingReason = false
    @UIState private var reasonText = ""

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.completion)
            Text(message).font(.callout).lineLimit(1)
            Spacer(minLength: .zero)
            if canEditReason {
                Button("改原因") { editingReason = true }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .popover(isPresented: $editingReason) {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            Text("修改改期原因").font(.headline)
                            TextField("单行原因", text: $reasonText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                            HStack {
                                Spacer()
                                Button(PlannerLayout.cancel) { editingReason = false }
                                Button("保存") {
                                    onUpdateReason(reasonText)
                                    editingReason = false
                                }
                                .disabled(reasonText.clean.isEmpty)
                                .mistPrimaryAction()
                            }
                        }
                        .padding(MistLayout.interval)
                    }
            }
            Button("撤销", action: onUndo)
                .buttonStyle(.plain).foregroundStyle(Ink.accent).fontWeight(.medium)
            IconButton("xmark", "关闭提示", action: onDismiss)
        }
        .padding(.horizontal, MistLayout.interval)
        .frame(height: 34)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(Ink.accent.opacity(0.4), lineWidth: MistLayout.separator)
                .allowsHitTesting(false)
        }
    }
}
