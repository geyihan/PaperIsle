import SwiftUI
import IsleCore
import OSLog

enum GanttMoveUI {
    static let title = "调整任务排期", icon = "calendar.badge.clock"
    static let local = "仅本机", remote = "写回 OmniFocus", submit = "确认写入 OmniFocus"
    static let saved = "已调整本机计划日，截止时间未变。", saving = "正在写入并核对…"
    static let original = "本机计划", external = "外部计划", target = "新计划日", deadline = "截止时间"
    static let unchanged = "保持不变", none = "未设置", reason = "改期原因"
    static let placeholder = "必填，记录在纸屿的改期历史中"
    static let localHint = "仅调整纸屿的计划日，OmniFocus 中的时间保持不变。"
    static let markdown = "仅调整纸屿的计划日，Markdown 原文保持不变。"
    static let history = "保留最初计划日和已保存的周复盘。"
    static let syncHint = "仅更改外部计划日期。核对成功后，本机跟随更新并自动记录同步原因。"
    static let noTime = "没有可沿用的外部计划时刻。可在任务详情中设置。"
    static let width: CGFloat = 502, lines = 3
    static let next = " → "
    static func shift(from source: Date, to target: Date) -> String {
        let calendar = PlanPolicy.calendar
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: source), to: target).day ?? .zero
        if days == .zero { return unchanged }
        return days > .zero ? "延后 \(days) 天" : "提前 \(-days) 天"
    }
}

/// The choice of destination is explicit for every move. Switching it never
/// saves a local draft or copies the private reason into an external change.
struct GanttMoveSheet: View {
    enum Outcome: Equatable { case local, synced, unknown(String) }
    private typealias UI = GanttMoveUI
    private typealias Layout = PlannerLayout
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    private let change: GanttMove
    private let project: String
    private let anchor: GanttScrollAnchor
    private let writer: OmniTaskWriter
    private let reader: OmniPlanReader
    private let finish: (Outcome) -> Void
    @UIState private var day: Date
    @UIState private var remote = false
    @UIState private var reason = ""
    @UIState private var saving = false
    @UIState private var failure: String?
    @UIState private var uncertain: String?
    @UIState private var zoneChanged = false

    init(model: Workspace, change: GanttMove, project: String, anchor: GanttScrollAnchor,
         writer: OmniTaskWriter, reader: OmniPlanReader, finish: @escaping (Outcome) -> Void) {
        self.model = model
        self.store = model.plans
        self.sync = model.omniRefresh
        self.change = change
        self.project = project
        self.anchor = anchor
        self.writer = writer
        self.reader = reader
        self.finish = finish
        _day = State(initialValue: change.target)
    }

    private var external: Bool { change.item.origin == .omniFocus }
    private var hint: String {
        if remote { return UI.syncHint }
        if external { return change.remoteTime == nil ? UI.noTime : UI.localHint }
        return change.item.origin == .markdown ? UI.markdown : UI.history
    }

    private var validation: String? {
        guard !zoneChanged, store.generation == change.version else { return PlanArchivePolicy.stale.message }
        if external {
            guard model.omniEnabled else { return ExtensionPreferences.unavailable.message }
            guard !sync.requiresRefresh else { return OmniWritePolicy.pending.message }
        }
        do {
            try change.validate(day: day, remote: remote)
            if !remote { try WeekSchedule.checkReason(reason) }
            return nil
        } catch { return error.localizedDescription }
    }

    private var canSave: Bool {
        !saving && uncertain == nil && validation == nil && (remote || !reason.clean.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label(UI.title, systemImage: UI.icon).font(.title3.weight(.semibold))
                Spacer()
                Text(change.item.origin.label).foregroundStyle(Ink.secondary)
            }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
            Divider()
            VStack(alignment: .leading, spacing: Layout.gap) {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(verbatim: change.item.title).font(.headline)
                        .lineLimit(PlanCreationUI.lines).help(change.item.title)
                    Text(verbatim: project).foregroundStyle(Ink.secondary)
                        .lineLimit(1).truncationMode(.middle).help(project)
                }
                if external {
                    Picker(PlanCreationUI.destination, selection: $remote) {
                        Text(UI.local).tag(false)
                        Text(UI.remote).tag(true).disabled(change.remoteTime == nil)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                dates
                if !remote {
                    field(UI.reason) {
                        TextField(UI.placeholder, text: $reason).textFieldStyle(.roundedBorder)
                            .accessibilityLabel(UI.reason)
                    }
                }
                let alert = uncertain ?? (saving ? nil : validation ?? failure)
                let message = alert ?? (saving ? UI.saving : hint)
                Text(verbatim: message).font(.callout).foregroundStyle(alert == nil ? Ink.secondary : GanttDragUI.invalid)
                    .lineLimit(UI.lines).fixedSize(horizontal: false, vertical: true).help(message)
            }
            .disabled(saving || uncertain != nil)
            .padding(Layout.margin)
            Divider()
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                if let uncertain {
                    Button(PlanCreationUI.close) { finish(.unknown(uncertain)) }.keyboardShortcut(.cancelAction)
                } else {
                    Button(Layout.cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                    Button(remote ? UI.submit : PlanCreationUI.localSave, action: submit)
                        .modifier(PaperProminent(tinted: canSave)).disabled(!canSave)
                }
            }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
        }
        .frame(width: UI.width)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled()
        .onChange(of: remote) { failure = nil }
        .onChange(of: reason) { failure = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSSystemTimeZoneDidChange)) { _ in
            zoneChanged = true
        }
    }

    private var dates: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            if let original = change.item.planned {
                field(UI.original) { Text(PlanReport.Format.date(original)) }
                field(UI.target) {
                    DatePicker(UI.target, selection: Binding(get: { day }, set: {
                        day = PlanPolicy.calendar.startOfDay(for: $0)
                        failure = nil
                    }), in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
                    .labelsHidden().fixedSize()
                    Text(UI.shift(from: original, to: day)).foregroundStyle(Ink.accent)
                }
            }
            if external {
                field(UI.external) {
                    let before = change.remoteTime.map { PlanReport.Format.date($0, time: true) } ?? UI.none
                    if remote, let next = try? change.remoteDate(day: day) {
                        Text(before + UI.next + PlanReport.Format.date(next, time: true))
                    } else { Text(before) }
                }
            }
            field(UI.deadline) {
                if let due = change.item.due {
                    Text(PlanReport.Format.date(due, time: true))
                    Text(UI.unchanged).foregroundStyle(Ink.secondary)
                } else { Text(UI.none) }
            }
        }.monospacedDigit()
    }

    private func field<Content: View>(_ title: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(spacing: MistLayout.interval) {
            Text(title).frame(width: Layout.fieldWidth, alignment: .leading).foregroundStyle(Ink.secondary)
            value()
        }
    }

    private func submit() {
        guard canSave, !model.omniWrites.busy, sync.reading == nil else { return }
        saving = true
        failure = nil
        anchor.restore = anchor.scroll?.contentView.bounds.minY
        anchor.restoringTask = change.item.id
        PlanArchivePolicy.log.info("Gantt move submitted, remote=\(remote)")
        Task { @MainActor in
            defer { saving = false }
            do {
                guard validation == nil else { throw PlanArchivePolicy.stale }
                if !remote {
                    try change.saveLocal(day: day, reason: reason, store: store)
                    finish(.local)
                    return
                }
                let draft = try change.remoteDraft(day: day, store: store)
                let result = try await model.omniWrites.apply(draft, store: store, sync: sync,
                    preferences: { model.extensions }, writer: writer, reader: reader) {
                    model.taskLinks.reload()
                    if let issue = model.taskLinks.issue { throw Problem(issue) }
                    return model.taskLinks.items
                }
                switch result {
                case .saved: finish(.synced)
                case .needsRefresh(let message):
                    anchor.clear()
                    uncertain = message
                }
            } catch {
                anchor.clear()
                failure = error.localizedDescription
                PlanArchivePolicy.log.warning("Gantt move rejected, remote=\(remote)")
            }
        }
    }
}
