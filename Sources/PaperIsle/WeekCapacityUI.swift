import SwiftUI
import IsleCore
import OSLog

struct PlanCapacityPopover: View {
    private enum UI {
        static let width: CGFloat = 454
        static let step = 30
        static let mode = "负荷模式", workMinutes = "每日可用时长", count = "每日项数上限"
        static let block = "默认时间块", unavailable = "负荷统计包含推迟、阻塞或暂停项"
        static let reset = "恢复默认", save = "保存"
        static func countLabel(_ count: Int) -> String { "\(count) 项" }
    }
    static let heading = PlannerSettingsRoute.capacity.rawValue
    static let help = heading + "设置"
    @ObservedObject var store: PlanStore
    let close: () -> Void
    @UIState private var openingVersion: UUID
    @UIState private var draft: PlanCapacitySettings
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var showingCalendar: Bool
    @UIState private var error: String?

    init(store: PlanStore, version: UUID? = nil, calendarFirst: Bool = false, close: @escaping () -> Void) {
        self.store = store
        self.close = close
        _showingCalendar = SwiftUI.State(initialValue: calendarFirst)
        _openingVersion = SwiftUI.State(initialValue: version ?? store.generation)
        _draft = SwiftUI.State(initialValue: store.preferences.effectiveCapacity)
    }

    var body: some View {
        if showingCalendar {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                Button(AppleCalendarUI.back) { showingCalendar = false }
                ScrollView { AppleCalendarSettings() }
            }
            .padding(PlannerLayout.margin)
            .frame(width: AppleCalendarUI.size.width, height: AppleCalendarUI.size.height)
            .background(Ink.sheet)
            .foregroundStyle(Ink.primary)
        } else {
            capacity
        }
    }

    private var capacity: some View {
        let issue = PlanAvailabilityWindowEditor.issue(in: draft)
        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(Self.heading).font(.headline)
                Spacer()
                Picker(UI.mode, selection: $draft.mode) {
                    ForEach(PlanCapacitySettings.Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .navigationSegments().fixedSize()
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    dailyLimits
                    Divider()
                    PlanAvailabilityWindowEditor(settings: $draft)
                    Divider()
                    HStack {
                        Button(AppleCalendarUI.shortcut) { showingCalendar = true }
                        if includeCalendar { Text(AppleCalendarUI.count(CalendarBusyFeed.selection.count)) }
                    }
                    Text(AppleCalendarUI.link).font(.caption).foregroundStyle(Ink.secondary)
                    Toggle(UI.unavailable, isOn: $draft.includeUnavailableInWorkload)
                        .toggleStyle(.checkbox)
                }
                .padding(.trailing, MistLayout.gap)
            }
            if let problem = issue ?? error {
                Text(problem).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(UI.reset) {
                    draft = PlanCapacitySettings()
                    error = nil
                }
                Spacer()
                Button(PlannerLayout.cancel, action: close)
                Button(UI.save, action: save).mistPrimaryAction().disabled(issue != nil)
            }
        }
        .font(.callout)
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: PlannerLayout.editorHeight)
        .background(Ink.sheet)
        .foregroundStyle(Ink.primary)
        .onChange(of: draft) { _, _ in error = nil }
    }

    @ViewBuilder private var dailyLimits: some View {
        HStack {
            Text(UI.workMinutes).frame(width: PlannerLayout.filterWidth, alignment: .leading)
            Stepper(value: $draft.dailyWorkMinutes, in: PlanCapacitySettings.workMinutesRange, step: UI.step) {
                Text(PlanTimeModel.formatHours(draft.dailyWorkMinutes)).monospacedDigit()
            }
        }
        HStack {
            Text(UI.count).frame(width: PlannerLayout.filterWidth, alignment: .leading)
            Stepper(value: $draft.dailyCountLimit, in: WorkloadPolicy.capacityRange) {
                Text(UI.countLabel(draft.dailyCountLimit)).monospacedDigit()
            }
        }
        HStack {
            Text(UI.block).frame(width: PlannerLayout.filterWidth, alignment: .leading)
            Picker(UI.block, selection: $draft.defaultBlockMinutes) {
                ForEach(PlanCapacitySettings.blockChoices, id: \.self) { m in
                    Text(PlanTimeModel.formatMinutes(m)).tag(m)
                }
            }.labelsHidden().frame(width: PlannerLayout.filterWidth)
        }
    }

    private func save() {
        do {
            try store.checkRevision(openingVersion)
            try draft.validate()
            var updated = draft
            updated.availabilityWindows = try draft.availabilityWindows?.mapValues(PlanAvailabilityWindow.ordered)
            var next = store.preferences
            next.capacitySettings = updated == PlanCapacitySettings() ? nil : updated
            if next != store.preferences {
                try store.configure(next)
                let count = updated.availabilityWindows?.count ?? .zero
                PlanArchivePolicy.log.info("Planner capacity saved, weekday overrides \(count, privacy: .public)")
            }
            close()
        } catch {
            PlanArchivePolicy.log.notice("Planner capacity update rejected, keeping draft")
            self.error = error.localizedDescription
        }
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
