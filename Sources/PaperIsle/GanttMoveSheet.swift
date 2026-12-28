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
    static let impactHeight: CGFloat = 120
    static let impactRowHeight: CGFloat = 46
    static let split = "分段任务单独调整"
    static let pinned = "排期已固定"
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
    private let filter: PlanFilter
    private let projects: Set<String>
    private let visibility: String
    private let writer: OmniTaskWriter
    private let reader: OmniPlanReader
    private let finish: (Outcome) -> Void
    @UIState private var day: Date
    @UIState private var durationDays: Int
    @UIState private var syncDue = false
    @UIState private var cascadeLocal = false
    @UIState private var reviewed: GanttCascadePlan?
    @UIState private var cascadeIssue: String?
    @UIState private var remote = false
    @UIState private var reason = ""
    @UIState private var saving = false
    @UIState private var failure: String?
    @UIState private var uncertain: String?
    @UIState private var zoneChanged = false

    init(model: Workspace, change: GanttMove, project: String, anchor: GanttScrollAnchor,
         filter: PlanFilter, projects: Set<String>, visibility: String,
         writer: OmniTaskWriter, reader: OmniPlanReader, finish: @escaping (Outcome) -> Void) {
        self.model = model
        self.store = model.plans
        self.sync = model.omniRefresh
        self.change = change
        self.project = project
        self.anchor = anchor
        self.filter = filter
        self.projects = projects
        self.visibility = visibility
        self.writer = writer
        self.reader = reader
        self.finish = finish
        _day = State(initialValue: change.target)
        let currentDur = change.targetDurationDays ?? GanttScheduleSpan.durationDays(
            for: change.item,
            catalog: model.omniEnabled ? model.plans.catalog : nil,
            dailyWorkMinutes: model.plans.preferences.effectiveCapacity.dailyWorkMinutes
        )
        _durationDays = State(initialValue: currentDur)
    }

    private var external: Bool { change.item.origin == .omniFocus }
    private var isDurationOnly: Bool { change.kind == .resizeRight }
    private var isDueOnly: Bool { change.kind == .moveDue }
    private var canSyncDue: Bool {
        change.kind == .shiftBody && change.item.due != nil
    }
    private var needsReason: Bool {
        !remote && !isDurationOnly && !isDueOnly
    }
    private var cascadeInput: GanttCascadePlan.Input? {
        guard !isDueOnly, !zoneChanged, change.version == store.generation else { return nil }
        var source = change.item
        if !isDurationOnly { source.planned = day }
        if isDurationOnly || change.kind == .resizeLeft { source.durationDays = durationDays }
        if isDurationOnly && source.milestone == true { source.milestone = nil }
        guard let span = GanttScheduleSpan.resolve(for: source, planned: source.planned,
            catalog: model.omniEnabled ? store.catalog : nil, settings: store.preferences.effectiveCapacity)
        else { return nil }
        let scope = GanttDependencyChoices.Input(version: change.version, filter: filter,
                                                enabled: model.omniEnabled, visibility: visibility)
        return .init(scope: scope, projects: projects, zone: .current, end: span.estimatedEnd)
    }

    private var review: GanttCascadePlan? {
        guard let reviewed, reviewed.input == cascadeInput, reviewed.source == change.item else { return nil }
        return reviewed
    }

    private func prepareCascade(_ input: GanttCascadePlan.Input?) async {
        reviewed = nil
        cascadeIssue = nil
        cascadeLocal = false
        guard let input else { return }
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = input.scope.enabled ? store.catalog : nil, home = store.reportHome, source = change.item
        let task = Task.detached(priority: .userInitiated) {
            try GanttCascadePlan(input: input, source: source, items: items, catalog: catalog,
                                 preferences: preferences, dependencies: dependencies, home: home)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            guard !Task.isCancelled, input == cascadeInput else { return }
            reviewed = result
        } catch {
            guard !Task.isCancelled, input == cascadeInput else { return }
            cascadeIssue = error.localizedDescription
        }
    }

    private var hint: String {
        if isDurationOnly { return "调整本机工期天数，不修改截止日期或外部时间。" }
        if isDueOnly { return remote ? "仅更新 OmniFocus 截止日期，保留原截止时刻。" : "仅更新本机截止日期，保留原截止时刻。" }
        if remote { return syncDue ? "同步顺移 OmniFocus 计划日与截止日，保留原时刻。" : UI.syncHint }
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
            if isDurationOnly {
                guard PlanCapacitySettings.durationDaysRange.contains(durationDays) else { throw PlanPolicy.invalid }
                return nil
            }
            if isDueOnly {
                if !remote && external { throw PlanArchivePolicy.remoteOnly }
                _ = try change.remoteDueDate(day: day)
                return nil
            }
            if remote {
                if syncDue { _ = try change.remoteShiftBoth(day: day) }
                else { _ = try change.remoteDate(day: day) }
            } else {
                if syncDue && !external {
                    if let before = change.item.planned {
                        let cal = PlanPolicy.calendar
                        let d = cal.dateComponents([.day], from: cal.startOfDay(for: before), to: cal.startOfDay(for: day)).day ?? 0
                        guard d != 0 else { throw Problem("计划日没有变化。") }
                    }
                } else {
                    try change.validate(day: day, remote: false)
                }
                try WeekSchedule.checkReason(reason)
            }
            return nil
        } catch { return error.localizedDescription }
    }

    private var canSave: Bool {
        (!cascadeLocal || review?.preview.hasLocalSafeImpacts == true) && !saving && uncertain == nil && validation == nil && (!needsReason || !reason.clean.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label(UI.title, systemImage: UI.icon).font(.title3.weight(.semibold))
                Spacer()
                Text(change.item.origin.label).foregroundStyle(Ink.secondary)
            }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
            Divider()
            ScrollView {
                moveForm
            }
            .frame(maxHeight: Layout.editorHeight - Layout.topHeight * 2)
            .disabled(saving || uncertain != nil)
            Divider()
            controls
        }
        .frame(width: UI.width, height: Layout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled()
        .task(id: cascadeInput) { await prepareCascade(cascadeInput) }
        .onChange(of: remote) {
            failure = nil
            cascadeLocal = false
            if !remote && external { syncDue = false }
        }
        .onChange(of: reason) { failure = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSSystemTimeZoneDidChange)) { _ in
            zoneChanged = true
        }
    }

    private var moveForm: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: change.item.title).font(.headline)
                    .lineLimit(PlanCreationUI.lines).help(change.item.title)
                Text(verbatim: project).foregroundStyle(Ink.secondary)
                    .lineLimit(1).truncationMode(.middle).help(project)
            }
            if external && !isDurationOnly {
                Picker(PlanCreationUI.destination, selection: $remote) {
                    Text(UI.local).tag(false).disabled(isDueOnly)
                    Text(UI.remote).tag(true).disabled(!isDueOnly && change.remoteTime == nil)
                }.pickerStyle(.segmented).labelsHidden()
                .onAppear { if isDueOnly { remote = true } }
            }
            dates
            if canSyncDue {
                Toggle("同步顺移截止日", isOn: $syncDue)
                    .toggleStyle(.checkbox)
                    .disabled(external && !remote)
            }
            if needsReason {
                field(UI.reason) {
                    TextField(UI.placeholder, text: $reason).textFieldStyle(.roundedBorder)
                        .accessibilityLabel(UI.reason)
                }
            }
            cascadeSection
            let alert = uncertain ?? (saving ? nil : validation ?? failure)
            let message = alert ?? (saving ? UI.saving : hint)
            Text(verbatim: message).font(.callout).foregroundStyle(alert == nil ? Ink.secondary : GanttDragUI.invalid)
                .lineLimit(UI.lines).fixedSize(horizontal: false, vertical: true).help(message)
        }
        .padding(Layout.margin)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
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

    private var dates: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            if isDurationOnly {
                field("工期天数") {
                    Stepper(value: $durationDays, in: PlanCapacitySettings.durationDaysRange) {
                        Text("\(durationDays) 天").monospacedDigit().fontWeight(.medium)
                    }
                }
            } else if isDueOnly {
                field("新截止日") {
                    DatePicker("新截止日", selection: Binding(get: { day }, set: {
                        day = PlanPolicy.calendar.startOfDay(for: $0)
                        failure = nil
                    }), in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
                    .labelsHidden().fixedSize()
                }
            } else if let original = change.item.planned {
                field(UI.original) { Text(PlanReport.Format.date(original)) }
                field(UI.target) {
                    DatePicker(UI.target, selection: Binding(get: { day }, set: {
                        day = PlanPolicy.calendar.startOfDay(for: $0)
                        failure = nil
                    }), in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
                    .labelsHidden().fixedSize()
                    Text(UI.shift(from: original, to: day)).foregroundStyle(Ink.accent)
                }
                if change.kind == .resizeLeft {
                    field("调整后工期") {
                        Stepper(value: $durationDays, in: PlanCapacitySettings.durationDaysRange) {
                            Text("\(durationDays) 天").monospacedDigit()
                        }
                    }
                }
            }
            if external && !isDurationOnly && !isDueOnly {
                field(UI.external) {
                    let before = change.remoteTime.map { PlanReport.Format.date($0, time: true) } ?? UI.none
                    if remote && syncDue, let next = try? change.remoteShiftBoth(day: day) {
                        Text(before + UI.next + PlanReport.Format.date(next.planned, time: true))
                    } else if remote, let next = try? change.remoteDate(day: day) {
                        Text(before + UI.next + PlanReport.Format.date(next, time: true))
                    } else { Text(before) }
                }
            }
            if let deferred = change.bounds.deferred {
                field("最早开始") { Text(PlanReport.Format.date(deferred, time: true)) }
            }
            if let inherited = change.bounds.inheritedDue {
                field("上级截止") { Text(PlanReport.Format.date(inherited, time: true)) }
            }
            field(UI.deadline) {
                if let due = change.item.due {
                    Text(PlanReport.Format.date(due, time: true))
                    if isDueOnly, let target = try? change.remoteDueDate(day: day) {
                        Text(UI.next + PlanReport.Format.date(target, time: true))
                    } else if remote && syncDue, let next = try? change.remoteShiftBoth(day: day) {
                        Text(UI.next + PlanReport.Format.date(next.due, time: true))
                    } else if !isDueOnly {
                        Text(syncDue ? "同步顺移" : UI.unchanged).foregroundStyle(syncDue ? Ink.accent : Ink.secondary)
                    }
                } else { Text(UI.none) }
            }
        }.monospacedDigit()
    }

    @ViewBuilder
    private var cascadeSection: some View {
        let preview = review?.preview ?? CascadePreview(impacts: [])
        if let cascadeIssue {
            Text(cascadeIssue).font(.callout).foregroundStyle(.red)
        } else if preview.blocked {
            Label("依赖超出当前范围、缺少日期、存在闭环或日期越界，无法连锁顺延。", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(PlanCalendarLayout.amber)
        } else if !preview.impacts.isEmpty {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                HStack {
                    Label("依赖影响预览（\(preview.impacts.count) 项）", systemImage: "arrow.triangle.branch")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(PlanCalendarLayout.amber)
                    Spacer()
                }
                List(preview.impacts) { impact in
                    impactRow(impact)
                }
                .listStyle(.plain)
                .frame(height: min(UI.impactHeight, CGFloat(preview.impacts.count) * UI.impactRowHeight))
                .accessibilityLabel("全部顺延影响")
                if !remote && preview.hasLocalSafeImpacts {
                    Toggle("同时顺延 \(preview.localChanges.count) 项本机任务，跳过冲突和外部变动", isOn: $cascadeLocal)
                        .toggleStyle(.checkbox).font(.caption)
                }
            }
            .padding(MistLayout.gap)
            .background(PlanCalendarLayout.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
    }

    private func impactRow(_ impact: CascadeImpact) -> some View {
        let status = impact.item.scheduleParts != nil ? UI.split : impact.item.hasSchedulePin ? UI.pinned :
            impact.dueConflict ? "超截止" : impact.isRemote ? "外部单独确认" :
            impact.applicable ? "本机可顺延" : "需单独核对"
        let dates = PlanReport.Format.date(impact.originalStart, time: false) + UI.next +
            PlanReport.Format.date(impact.suggestedStart, time: false)
        let details = [impact.item.plannedClock.map { "保留 " + $0.label },
                       impact.deferredUntil.map { "延后至 " + PlanReport.Format.date($0, time: true) },
                       impact.deadline.map { "截止 " + PlanReport.Format.date($0, time: true) }]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: impact.item.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(dates).monospacedDigit().fixedSize()
                Text(status).foregroundStyle(impact.dueConflict ? Color.red : Ink.secondary).fixedSize()
            }
            if !details.isEmpty { Text(details).foregroundStyle(Ink.secondary) }
        }
        .font(.caption)
        .help([impact.item.title, dates, details, status].joined(separator: " · "))
        .accessibilityElement(children: .combine)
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
                let approval = cascadeLocal && !remote ? review : nil
                if cascadeLocal && !remote && approval?.preview.hasLocalSafeImpacts != true {
                    throw GanttLagPolicy.stale
                }
                let safeCascade = approval?.preview.localChanges ?? []
                if isDurationOnly {
                    try change.saveLocalDuration(days: durationDays, store: store, cascade: safeCascade, review: approval)
                    finish(.local)
                    return
                }
                if !remote {
                    if isDueOnly {
                        try change.saveLocalDue(day: day, store: store)
                    } else if syncDue || change.kind == .resizeLeft || !safeCascade.isEmpty {
                        let dur: Int? = change.kind == .resizeLeft ? durationDays : nil
                        try change.saveLocalShift(day: day, syncDue: syncDue, durationDays: dur,
                                                  reason: reason, store: store, cascade: safeCascade, review: approval)
                    } else {
                        try change.saveLocal(day: day, reason: reason, store: store)
                    }
                    finish(.local)
                    return
                }
                let draft: OmniEditDraft
                if isDueOnly {
                    draft = try change.remoteDueDraft(day: day, store: store)
                } else if syncDue {
                    draft = try change.remoteShiftBothDraft(day: day, store: store)
                } else {
                    draft = try change.remoteDraft(day: day, store: store)
                }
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
