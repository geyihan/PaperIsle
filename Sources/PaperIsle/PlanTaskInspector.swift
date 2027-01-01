import SwiftUI
import IsleCore
import OSLog

private enum TaskInspectorUI {
    static let timeWidth: CGFloat = 62
    static let nextDay = 1
    static let noteLines = 2...6
    static let titleLines = 1...3
    static let timeFormat = "%02d"
    static let heading = "任务详情", close = "关闭任务详情"
    static let name = "任务名称", state = "任务状态"
    static let slot = "智能排期", advanced = "完整编辑…"
    static let extra = "计划外任务", extraHelp = "单独统计完成量，不计入计划完成率。"
    static let finished = "完成于", parts = "分段排期"
    static func partSummary(_ count: Int, _ minutes: Int) -> String {
        "\(count) 段 · " + PlanTimeModel.formatMinutes(minutes)
    }
    static let when = "排期", date = "计划日", today = "今天", tomorrow = "明天", clear = "清除排期"
    static let fromOmni = "来自 OmniFocus", adjust = "本机调整"
    static let scheduled = "排期只标记时段。手动开始、记录本次完成内容或实际用时后才显示进行中。"
    static let automatic = "自动", progressed = "进行中 · 已记录完成内容", logged = "进行中 · 已记录实际用时"
    static let missed = "已错过 · 执行情况待核对"
    static let time = "开始时间", hour = "时", minute = "分", untimed = "仅安排日期"
    static let reason = "改期原因（必填）", due = "截止时间", noDue = "无截止时间"
    static let estimate = "预计时长", unestimated = "未估时", presets = "常用时长"
    static func estimateEvidence(_ result: WeekForecast.Result) -> String {
        "同项目同名任务近 \(result.sampleCount) 次 · 实耗中位数 " + PlanTimeModel.formatMinutes(result.medianMinutes)
    }
    static func adoptEstimate(_ minutes: Int) -> String { "采用 " + PlanTimeModel.formatMinutes(minutes) }
    static let adoptHelp = "仅填入当前草稿。保存后可按新估时预览智能排期。"
    static let project = "输入或选择项目", tags = "标签，用逗号分隔", removeTag = "移除标签 "
    static let restoreProject = "恢复原项目"
    static let note = "本机备注", placeholder = "记录学习进度、下一步或其他说明"
    static let open = "打开原文", link = "关联原文", history = "改期记录", arrow = " → "
    static let missing = "来源未找到", openOmni = "打开 OmniFocus", editOmni = "编辑并同步…"
    static let remote = "排期和备注保存在本机。修改外部任务需单独确认。"
    static let markdown = "保存在本机计划，Markdown 原文保持不变。"
    static let save = "保存", edited = "有未保存的更改", needTitle = "请填写任务名称"
    static let needReason = "请填写改期原因", discard = "放弃未保存的更改？", abandon = "放弃更改"
    static let checking = "正在核对其他任务的时段…"
    static let unchecked = "无法核对其他任务的时段，请手动检查。"
    static let override = "仍然保存", overrideLocal = "仍保存到本机"
    static let confirm = "已保存的任务保持不变。"
    static let stale = "任务已更新。已保留输入，重新载入会放弃更改。"
    static let removed = "当前任务已移除或进入下一周期，无法保存。"
    static let slotIcon = "calendar.badge.clock", closeIcon = "xmark"
    static let pin = "固定排期", pinHelp = "自动排期跳过此任务，仍可手动调整。"
    static let removeIcon = "xmark.circle.fill", fileIcon = "doc.text", tagIcon = "tag"
}

struct PlanTaskInspector: View {
    private typealias UI = TaskInspectorUI
    static let width = PlannerLayout.inspectorWidth
    @ObservedObject var model: Workspace
    @ObservedObject var state: PlanTaskInspectorState
    let more: (PlanItem) -> Void
    let write: (OmniEditTarget) -> Void
    let saved: (PlanItem) -> Void
    var suggest: ((PlanItem) -> Void)? = nil
    var estimateFilter: PlanFilter? = nil
    var progressArrange: ((PlanItem) -> Void)? = nil
    private enum Follow {
        case reserve(PlanItem, UUID)
        case material(PlanProgressRequest, PlanItem)
    }
    @UIState private var follow: Follow?
    // SwiftUI may clear the presentation binding before invoking the alert action.
    // Keep the pending request in the state until the matching action consumes it.
    @UIState private var confirmation: PlanTaskInspectorState.Change?

    private func resumeAfterProgress() {
        guard let action = follow else { return }
        follow = nil
        let store = model.plans
        do {
            guard !state.protectsInput, !model.inProgress else { throw PlanArchivePolicy.stale }
            switch action {
            case .reserve(let task, let version):
                try store.checkRevision(version)
                guard store.items.contains(task) else { throw PlanArchivePolicy.stale }
                progressArrange?(task)
            case .material(let request, let target):
                try store.checkRevision(request.version)
                guard store.items.contains(request.item), let key = target.key,
                      request.item.documentKeys.contains(key), let source = model.materialEntry(key),
                      model.isTaskSourceCurrent(source) else { throw ExistingTaskLink.staleDocument }
                try model.revealPlan(target)
            }
        } catch { model.notify(error.localizedDescription) }
    }

    private func progressSheet(_ request: PlanProgressRequest) -> some View {
        let schedule: (PlanItem) -> Void = { task in
            follow = .reserve(task, model.plans.generation)
        }
        return PlanProgressSheet(model: model, request: request, saved: saved,
                                 arrange: progressArrange == nil ? nil : schedule,
                                 reveal: { follow = .material(request, $0) })
            .id(request.id)
    }

    private var childEditor: Binding<PlanTaskInspectorState.ChildEditor?> {
        let id = state.child?.id
        return Binding(get: { state.child }, set: { next in
            if next == nil, let id { state.dismissChild(id, model: model) }
        })
    }

    var body: some View {
        if let draft = state.draft {
            InspectorFields(model: model, store: model.plans, state: state, draft: draft,
                            more: more, write: write, saved: saved, suggest: suggest, estimateFilter: estimateFilter)
                .id(draft.id)
                .frame(width: Self.width)
                .background(Ink.sheet)
                .sheet(item: childEditor, onDismiss: resumeAfterProgress) { editor in
                    switch editor {
                    case .progress(let request):
                        progressSheet(request)
                    case .workLog(let request):
                        WorkLogSheet(store: model.plans, request: request, saved: saved, active: { model.focusSession })
                    case .parts(let draft, let target):
                        SegmentRescheduleSheet(store: model.plans, omniEnabled: model.omniEnabled,
                                               saved: saved, draft: draft, target: target).id(draft.id)
                    }
                }
                .onChange(of: state.pending?.id, initial: true) { _, _ in confirmation = state.pending }
                .alert(item: $confirmation) { change in
                    Alert(title: Text(UI.discard), message: Text(UI.confirm),
                          primaryButton: .destructive(Text(UI.abandon)) { state.discard(change, model: model) },
                          secondaryButton: .cancel(Text(TaskPanelLayout.keepEditing)) { state.cancel(change) })
                }
        }
    }
}

private struct InspectorFields: View {
    private struct Boundary: Equatable {
        let next: Date?
        let revision: UUID
    }

    typealias UI = TaskInspectorUI
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var state: PlanTaskInspectorState
    @ObservedObject var draft: PlanTaskInspectorDraft
    @Environment(\.paperStyle) private var style
    let more: (PlanItem) -> Void
    let write: (OmniEditTarget) -> Void
    let saved: (PlanItem) -> Void
    let suggest: ((PlanItem) -> Void)?
    let estimateFilter: PlanFilter?
    @UIState private var error: String?
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var checkedTime: InspectorTimeChange?
    @UIState private var conflict: String?
    @UIState private var clockRevision = UUID()
    @UIState private var saving: Task<Void, Never>?

    private var timeChange: InspectorTimeChange? {
        guard !stale, item.scheduleParts == nil else { return nil }
        return InspectorTimeChange(original: draft.original, proposed: item, version: store.generation,
                                   omniEnabled: model.omniEnabled, settings: store.preferences.effectiveCapacity)
    }
    private var saveTitle: String {
        if timeChange != nil, checkedTime == timeChange, conflict != nil {
            return remote ? UI.overrideLocal : UI.override
        }
        return remote ? PlanCreationUI.localSave : UI.save
    }

    private var item: PlanItem { draft.form.item }
    private var remote: Bool { draft.original.origin == .omniFocus }
    private var current: PlanItem? { draft.current(in: store) }
    private var stale: Bool { current != draft.original || draft !== state.draft }
    private var blocked: Bool { stale || draft.dirty || state.pending != nil || model.inProgress }
    private var historyFull: Bool { item.moves.count >= PlanPolicy.maxMoves }
    private var directory: PlanTaskInspectorDraft.Directory { .init(model) }
    private var validation: String? {
        if draft.family && draft.changedProject { return PlanOutlineUI.locked }
        if item.title.clean.isEmpty { return UI.needTitle }
        if draft.needsReason && draft.form.reason.clean.isEmpty { return UI.needReason }
        return nil
    }

    var body: some View {
        let progress = PlanExecution(item, at: .now, catalog: catalog, settings: store.preferences.effectiveCapacity)
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.gap) {
                Text(UI.heading).font(.headline)
                Text(item.origin.label).font(.caption).foregroundStyle(Ink.secondary)
                Spacer()
                IconButton(UI.closeIcon, UI.close, action: state.close).keyboardShortcut(.cancelAction)
            }
            .frame(height: PlannerLayout.stripHeight)
            .padding(.horizontal, MistLayout.toolbarInset)
            .padding(.top, PlannerLayout.stripInset(plain: style == .plain))
            .padding(.bottom, MistLayout.verticalInset)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                    identity(progress)
                    Divider()
                    schedule
                    Divider()
                    classifications
                    GoalTaskInspectorSection(model: model, item: draft.original)
                    Divider()
                    documents
                    notes
                    history
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textFieldStyle(.roundedBorder)
                .padding(MistLayout.toolbarInset)
            }.frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .disabled(saving != nil)
        .onDisappear { saving?.cancel() }
        .onChange(of: store.generation, initial: true) { _, _ in state.refresh(model: model) }
        .task(id: directory) { await draft.loadDirectory(directory, model: model) }
        .task(id: timeChange) { await checkTime(timeChange) }
        .task(id: Boundary(next: progress.nextChange, revision: clockRevision)) {
            guard let next = progress.nextChange else { return }
            let delay = next.timeIntervalSinceNow
            guard delay.isFinite else { return }
            if delay > .zero {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
            if !Task.isCancelled { clockRevision = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clockRevision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clockRevision = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            clockRevision = UUID()
        }
        .onChange(of: item) { _, _ in error = nil }
    }

    private func checkTime(_ change: InspectorTimeChange?) async {
        checkedTime = nil
        conflict = nil
        guard let change else { return }
        do {
            try await Task.sleep(for: MeetingSchedule.debounce)
            guard change == timeChange else { return }
            let original = draft.original, items = store.items, preferences = store.preferences
            let catalog = change.omniEnabled ? store.catalog : nil, dependencies = store.dependencies
            let worker = Task.detached(priority: .userInitiated) {
                try PlannerTimeConflicts.notice(for: change.proposal(original), items: items,
                                                preferences: preferences, catalog: catalog,
                                                dependencies: dependencies, omniEnabled: change.omniEnabled)
            }
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            guard !Task.isCancelled, change == timeChange else { return }
            conflict = result
        } catch {
            guard !Task.isCancelled, change == timeChange else { return }
            conflict = UI.unchecked
        }
        checkedTime = change
    }

    private var catalog: OmniCatalog? { model.omniEnabled ? store.catalog : nil }

    @ViewBuilder private func identity(_ progress: PlanExecution) -> some View {
        let phase = progress.phase
        let label = phase == .missed ? UI.missed : phase.label
        if remote {
            Text(verbatim: item.title).font(.title3.weight(.semibold)).textSelection(.enabled)
            HStack {
                Text(item.missing ? UI.missing : label)
                    .foregroundStyle(item.missing ? Ink.secondary : phase.color)
                    .help(UI.scheduled)
                Spacer()
                if model.omniEnabled && !item.missing {
                    Button(UI.openOmni) {
                        guard !blocked else { return }
                        Task {
                            do { try await model.openOmni(draft.original) }
                            catch { self.error = error.localizedDescription }
                        }
                    }.disabled(blocked)
                    if item.status != .cancelled, let catalog = store.catalog, catalog.supportsWriting,
                       let id = item.remoteID, catalog.displayOnly?.contains(id) != true {
                        Button(UI.editOmni) {
                            if !blocked { write(.edit(draft.original)) }
                        }.disabled(blocked || model.omniRefresh.requiresRefresh)
                    }
                }
            }.controlSize(.small)
            Text(UI.remote).font(.caption).foregroundStyle(Ink.secondary)
        } else {
            TextField(UI.name, text: $draft.form.item.title, axis: .vertical)
                .font(.title3.weight(.semibold)).lineLimit(UI.titleLines)
            // Keep automatic progress separate from the editable, stored state.
            let automatic = progress.status != item.status
            Picker(UI.state, selection: Binding(get: { item.status }, set: { value in
                perform { draft.form.item = try PlanWorkflow.updating(item, status: value) }
            })) {
                ForEach(PlanStatus.allCases) { choice in
                    Text(automatic && choice == .todo ? UI.automatic : choice.label).tag(choice)
                }
            }.pickerStyle(.segmented).labelsHidden()
                .disabled(draft.form.repeatStatusLocked(since: draft.original))
            if automatic {
                Text(item.actualSeconds > .zero ? UI.logged : UI.progressed)
                    .font(.caption).foregroundStyle(Ink.accent).help(UI.scheduled)
            } else if phase.hasReservationLabel {
                Text(label).font(.caption).foregroundStyle(phase.color).help(UI.scheduled)
            }
            if item.origin == .markdown {
                Text(UI.markdown).font(.caption).foregroundStyle(Ink.secondary)
            }
        }
        if let completed = item.completed {
            row(UI.finished) { Text(completed.formatted(TaskPanelLayout.date)) }
        }
        Toggle(UI.extra, isOn: $draft.form.item.extra).toggleStyle(.checkbox).help(UI.extraHelp).font(.callout)
        PlanWorkLogView(store: store, item: draft.original, present: state.present).disabled(blocked)
        if PlanProgressRequest.eligible(draft.original, omniEnabled: model.omniEnabled, catalog: store.catalog) {
            HStack(spacing: MistLayout.gap) {
                if let hint = ProgressEntryUI.hint(draft.original) {
                    Text(verbatim: hint).font(.callout).foregroundStyle(Ink.secondary)
                        .lineLimit(UI.titleLines).help(hint)
                }
                Spacer(minLength: .zero)
                Button(ProgressEntryUI.label(draft.original)) {
                    state.present(.progress(.init(item: draft.original, version: store.generation)))
                }.controlSize(.small).disabled(blocked || store.issue != nil ||
                                              (remote && model.omniRefresh.requiresRefresh))
            }
        }
        if item.isUnfinished, item.scheduleParts == nil {
            HStack(spacing: MistLayout.interval) {
                if draft.original.isUnfinished, let suggest {
                    Button(UI.slot, systemImage: UI.slotIcon) {
                        if !blocked, item.schedulePinned != true { suggest(draft.original) }
                    }.disabled(blocked || item.schedulePinned == true)
                }
                if item.planned != nil {
                    Toggle(UI.pin, isOn: Binding(get: { item.schedulePinned == true }, set: {
                        draft.form.item.schedulePinned = $0 ? true : nil
                    }))
                    .toggleStyle(.checkbox).help(UI.pinHelp).font(.callout)
                }
            }
        }
    }

    @ViewBuilder private var schedule: some View {
        HStack(spacing: MistLayout.interval) {
            Text(UI.when).font(.headline)
            Spacer()
            if item.scheduleParts == nil {
                Button(UI.today) { draft.setDay(.now) }
                Button(UI.tomorrow) { draft.setDay(PlanPolicy.calendar.date(byAdding: .day, value: UI.nextDay, to: .now)) }
                if item.planned != nil { Button(UI.clear) { draft.setDay(nil) }.disabled(item.localRepeat != nil) }
            }
        }.controlSize(.small).disabled(historyFull || draft.form.repeatLocked(since: draft.original))
        if historyFull {
            Text(PlanArchivePolicy.historyFull.message).font(.caption).foregroundStyle(Ink.secondary)
        }
        PlanPartsEditor(store: store, item: draft.original, showEditor: state.present)
            .disabled(blocked || item.localRepeat != nil)
        if let parts = item.scheduleParts {
            if !item.isUnfinished {
                row(UI.parts) { Text(UI.partSummary(parts.count, item.scheduledPartMinutes)) }
            }
        } else if let day = item.planned {
            row(UI.date) {
                DatePicker(UI.date, selection: Binding(get: { day }, set: { draft.setDay($0) }),
                           in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: .date)
                    .labelsHidden().disabled(historyFull || draft.form.repeatLocked(since: draft.original))
            }
            time.disabled(draft.form.repeatLocked(since: draft.original))
        } else {
            Text(PlanScope.unscheduled.rawValue).font(.callout).foregroundStyle(Ink.secondary)
        }
        if draft.needsReason { TextField(UI.reason, text: $draft.form.reason) }
        LocalRepeatEditor(item: $draft.form.item, original: draft.original,
                          hasFamily: draft.directory != directory || draft.family)
        VStack(alignment: .leading, spacing: .zero) {
            estimate
            if let estimateFilter, !blocked, store.issue == nil, WeekEstimateHistory.canOffer(item) {
                InspectorEstimateHint(store: store, item: draft.original, filter: estimateFilter,
                                      omniEnabled: model.omniEnabled, clock: clockRevision) { minutes in
                    guard !blocked else { return }
                    draft.adoptEstimate(minutes)
                }
            }
        }
        row(UI.due) {
            if remote {
                Text(item.due?.formatted(TaskPanelLayout.date) ?? UI.noDue)
            } else {
                Toggle(UI.due, isOn: Binding(get: { item.due != nil }, set: {
                    draft.form.item.due = $0 ? (draft.original.due ?? TaskPanelLayout.defaultDue) : nil
                })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                if let due = item.due {
                    DatePicker(UI.due, selection: Binding(get: { due }, set: { draft.form.item.due = $0 }),
                               in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden().controlSize(.small)
                }
            }
        }
        if includeCalendar, item.scheduleParts == nil, let range = try? MeetingSchedule.interval(
            for: item, catalog: model.omniEnabled ? store.catalog : nil, settings: store.preferences.effectiveCapacity
        ) {
            MeetingWarningLabel(interval: range)
        }
    }

    private var time: some View {
        row(UI.time) {
            if item.plannedClock == nil, let day = item.planned,
               let synced = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog) {
                Text(synced.label).monospacedDigit()
                Text(UI.fromOmni).font(.caption).foregroundStyle(Ink.secondary)
                Spacer(minLength: .zero)
                Button(UI.adjust) { draft.form.item.plannedClock = synced }.controlSize(.small)
            } else {
                localTime
            }
        }
    }

    @ViewBuilder private var localTime: some View {
        Toggle(UI.time, isOn: Binding(get: { item.plannedClock != nil }, set: {
            draft.form.item.plannedClock = $0 ? (draft.original.plannedClock ?? store.preferences.effectiveCapacity.workdayStart) : nil
        })).toggleStyle(.switch).labelsHidden().controlSize(.small)
        if let clock = item.plannedClock {
            timePicker(UI.hour, value: clock.hour, maximum: PlanClock.maxHour) {
                draft.form.item.plannedClock = PlanClock(hour: $0, minute: clock.minute)
            }
            timePicker(UI.minute, value: clock.minute, maximum: PlanClock.maxMinute) {
                draft.form.item.plannedClock = PlanClock(hour: clock.hour, minute: $0)
            }
        } else { Text(UI.untimed).foregroundStyle(Ink.secondary) }
    }

    private func timePicker(_ name: String, value: Int, maximum: Int, update: @escaping @MainActor @Sendable (Int) -> Void) -> some View {
        HStack(spacing: MistLayout.compact) {
            Picker(name, selection: Binding(get: { value }, set: { update($0) })) {
                ForEach(Int.zero...maximum, id: \.self) { Text(String(format: UI.timeFormat, $0)).tag($0) }
            }.labelsHidden().frame(width: UI.timeWidth)
            Text(name).font(.caption).foregroundStyle(Ink.secondary)
        }
    }

    private var estimate: some View {
        row(UI.estimate) {
            if remote || draft.form.estimateRange == nil {
                let value = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: model.omniEnabled ? store.catalog : nil)
                Text(value.map(PlanTimeModel.formatMinutes) ?? UI.unestimated)
            } else {
                Menu {
                    Button(UI.unestimated) { draft.form.item.estimatedMinutes = nil }
                    ForEach(PlanCapacitySettings.blockChoices, id: \.self) { minutes in
                        Button(PlanTimeModel.formatMinutes(minutes)) { draft.form.item.estimatedMinutes = minutes }
                            .disabled(draft.form.estimateRange?.contains(minutes) != true)
                    }
                } label: {
                    Text(item.estimatedMinutes.map(PlanTimeModel.formatMinutes) ?? UI.unestimated).monospacedDigit()
                }.fixedSize().help(UI.presets)
                if let minutes = item.estimatedMinutes, let range = draft.form.estimateRange {
                    Stepper(UI.estimate, value: Binding(get: { minutes }, set: { draft.form.item.estimatedMinutes = $0 }),
                            in: range).labelsHidden()
                }
            }
        }
    }

    @ViewBuilder private var classifications: some View {
        if remote || draft.family {
            row(TaskPanelLayout.project) {
                Text(verbatim: draft.original.project?.fullName ?? PlanGroup.project.unassigned)
                    .help(draft.family ? PlanOutlineUI.locked : (item.project?.fullName ?? ""))
                if draft.family && draft.changedProject {
                    Button(UI.restoreProject) { error = nil; draft.restoreProject() }.fixedSize()
                }
            }
        } else {
            HStack {
                TextField(UI.project, text: $draft.form.project)
                PlanFacetButton(model: model, form: $draft.form, group: .project, error: $error)
                    .disabled(draft.form.projects.isEmpty)
            }.disabled(draft.directory != directory)
        }
        if draft.original.project != nil, !draft.original.missing, draft.original.status.countsAsWork {
            row(ProjectHeadingUI.title) {
                ProjectHeadingMenu(item: draft.original, inspector: true).disabled(blocked)
            }
        }
        if !remote {
            HStack {
                TextField(UI.tags, text: $draft.form.tags)
                    .onSubmit { perform { try draft.form.addTags() } }
                PlanFacetButton(model: model, form: $draft.form, group: .tag, error: $error)
                    .disabled(draft.form.labels.isEmpty)
            }.disabled(draft.directory != directory)
        }
        ForEach(item.tags) { tag in
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.tagIcon).foregroundStyle(Ink.accent)
                Text(verbatim: tag.fullName)
                Spacer()
                if !remote {
                    Button { draft.form.item.tags.removeAll { $0.id == tag.id } } label: {
                        Image(systemName: UI.removeIcon)
                    }.buttonStyle(.plain).accessibilityLabel(UI.removeTag + tag.name)
                }
            }.font(.callout)
        }
    }

    @ViewBuilder private var documents: some View {
        if let key = item.key {
            let source = model.materialEntry(key)
            HStack {
                Image(systemName: UI.fileIcon).foregroundStyle(Ink.accent)
                Text(verbatim: source?.doc.title ?? MaterialPolicy.unavailable)
                    .lineLimit(PlannerLayout.periodLines).truncationMode(.middle)
                Spacer()
                Button(UI.open) {
                    guard !blocked else { return }
                    perform { try model.revealPlan(draft.original) }
                }.disabled(blocked || source == nil)
            }.accessibilityLabel(UI.link)
            if let quote = item.anchor?.quote ?? item.markdown?.text {
                Text(verbatim: quote).lineLimit(TaskPanelLayout.previewLines)
                    .font(.caption).foregroundStyle(Ink.secondary).textSelection(.enabled)
            }
        }
        TaskMaterialsView(model: model, item: $draft.form.item, picked: $draft.picked,
                          canReveal: !blocked, canEdit: !stale && (!remote || model.omniEnabled))
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(UI.note).font(.headline)
            TextField(UI.placeholder, text: $draft.form.item.note, axis: .vertical)
                .lineLimit(UI.noteLines).accessibilityLabel(UI.note)
        }
    }

    @ViewBuilder private var history: some View {
        if !item.moves.isEmpty {
            DisclosureGroup(UI.history + " · " + String(item.moves.count)) {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    ForEach(draft.historyPositions, id: \.self) { index in
                        let move = item.moves[index]
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            Text(dayLabel(move.from) + UI.arrow + dayLabel(move.to)).font(.callout.weight(.medium))
                            Text(verbatim: move.reason)
                            Text(move.at.formatted(TaskPanelLayout.date)).foregroundStyle(Ink.secondary)
                        }.font(.caption)
                    }
                }.padding(.top, MistLayout.gap)
            }
        }
    }

    private func dayLabel(_ value: Date?) -> String {
        value?.formatted(Desktop.dateFormat) ?? PlanScope.unscheduled.rawValue
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if stale {
                Text(current == nil ? UI.removed : UI.stale).font(.caption).foregroundStyle(.orange)
            } else if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if draft.dirty {
                if let validation {
                    Text(validation).font(.caption).foregroundStyle(Ink.secondary)
                } else if timeChange != checkedTime {
                    Text(UI.checking).font(.caption).foregroundStyle(Ink.secondary)
                } else if timeChange != nil, let conflict {
                    Text(conflict).font(.caption).foregroundStyle(.orange)
                } else {
                    Text(UI.edited).font(.caption).foregroundStyle(Ink.secondary)
                }
            }
            HStack {
                if stale, let current {
                    Button(TaskPanelLayout.reload) { state.open(current, model: model) }
                } else {
                    Button(UI.advanced) { if !blocked { more(draft.original) } }.disabled(blocked)
                }
                Spacer()
                Button(saveTitle, action: saveDraft)
                    .mistPrimaryAction().disabled(!draft.dirty || stale || validation != nil || model.inProgress || checkedTime != timeChange)
            }
        }.padding(.horizontal, MistLayout.toolbarInset).padding(.vertical, MistLayout.interval)
    }

    private func saveDraft() {
        guard saving == nil, checkedTime == timeChange else { return }
        let submission = PlanForm.Submission(draft.form, picked: draft.picked, model: model)
        let preview = checkedTime
        error = nil
        saving = Task { @MainActor in
            defer { saving = nil }
            do {
                let item = try await state.saveFromUI(draft, submission: submission, model: model) {
                    guard checkedTime == preview, preview == timeChange else { throw PlanArchivePolicy.stale }
                }
                saved(item)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: MistLayout.gap) {
            Text(title).foregroundStyle(Ink.secondary).frame(width: TaskPanelLayout.fieldLabel, alignment: .leading)
            content()
        }.font(.callout)
    }

    private func perform(_ operation: () throws -> Void) {
        error = nil
        do { try operation() } catch { self.error = error.localizedDescription }
    }
}

extension PlanTaskInspectorDraft {
    /// Preserve both manual edits and the original estimate. Changes still
    /// pass through the same conflict preview and explicit save as typing.
    func adoptEstimate(_ minutes: Int) {
        guard !dirty, WeekEstimateHistory.canOffer(original), form.estimateRange?.contains(minutes) == true,
              minutes > (original.estimatedMinutes ?? .zero) else { return }
        form.item.estimatedMinutes = minutes
    }
}

/// Resolve the selected project and source on the validated plan, outside
/// the SwiftUI update. A new filter or generation invalidates the old hint.
private struct InspectorEstimateHint: View {
    private typealias UI = TaskInspectorUI
    private struct Request: Equatable, Sendable {
        let generation: UUID
        let filter: PlanFilter
        let omniEnabled: Bool
        let watchesLinks: Bool
        let clock: UUID
    }
    private struct Evidence: Identifiable, Sendable {
        let id = UUID()
        let request: Request
        let result: WeekForecast.Result
        let baseline: WeekBaselineArchive.Snapshot
    }

    @ObservedObject var store: PlanStore
    let item: PlanItem
    let filter: PlanFilter
    let omniEnabled: Bool
    let clock: UUID
    let adopt: (Int) -> Void
    @UIState private var loaded: Evidence?

    private var request: Request {
        Request(generation: store.generation, filter: filter, omniEnabled: omniEnabled,
                watchesLinks: store.preferences.group == .library && !filter.selected.isEmpty, clock: clock)
    }

    var body: some View {
        let key = request
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            if let evidence = loaded, evidence.request == key {
                let result = evidence.result
                Text(UI.estimateEvidence(result)).font(.caption).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, MistLayout.compact)
                if let minutes = result.suggestedMinutes, minutes > (item.estimatedMinutes ?? .zero) {
                    Button(UI.adoptEstimate(minutes)) {
                        guard loaded?.id == evidence.id, request == key else { return }
                        do {
                            try store.checkRevision(key.generation)
                            if key.watchesLinks { try store.taskLinks.checkRevision() }
                            try WeekBaselineArchive(home: store.reportHome).check(evidence.baseline)
                            adopt(minutes)
                        } catch { loaded = nil }
                    }.controlSize(.small).help(UI.adoptHelp)
                }
            }
        }
        .task(id: key) { await load(key) }
        .task(id: loaded?.id) {
            guard let evidence = loaded, evidence.request == key, key.watchesLinks else { return }
            do { try await store.taskLinks.monitorRevision() }
            catch { if !Task.isCancelled, loaded?.id == evidence.id { loaded = nil } }
        }
        .task(id: loaded?.id) {
            guard let evidence = loaded, evidence.request == key else { return }
            let archive = WeekBaselineArchive(home: store.reportHome)
            do {
                try await LocalArchiveFile<WeekBaselinePolicy>.monitor(home: archive.home,
                                                                      allowMissing: evidence.baseline.isEmpty) {
                    try archive.check(evidence.baseline)
                }
            } catch { if !Task.isCancelled, loaded?.id == evidence.id { loaded = nil } }
        }
    }

    private func load(_ key: Request) async {
        guard key == request else { return }
        loaded = nil
        let verifyPlan = store.reviewRevisionCheck()
        let verifyLinks = key.watchesLinks ? store.taskLinks.reviewRevisionCheck() : nil
        let worker = Task.detached(priority: .utility) {
            [item, items = store.items, preferences = store.preferences, home = store.reportHome,
             catalog = key.omniEnabled ? store.catalog : nil, dependencies = store.dependencies] () throws -> Evidence? in
            try Task.checkCancellation()
            let archive = WeekBaselineArchive(home: home)
            let snapshot = try archive.read()
            let now = Date.now
            guard snapshot.weeks.allSatisfy({ $0.capturedAt <= now }) else { throw WeekBaselinePolicy.stale }
            guard let result = try WeekEstimateHistory.suggestion(
                for: item, items: items, preferences: preferences, filter: key.filter, catalog: catalog,
                dependencies: dependencies, before: now, history: snapshot.history
            ) else { return nil }
            try Task.checkCancellation()
            try verifyPlan()
            try verifyLinks?()
            try archive.check(snapshot)
            return Evidence(request: key, result: result, baseline: snapshot)
        }
        do {
            let estimate = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                 onCancel: { worker.cancel() })
            guard let estimate, !Task.isCancelled, key == request, store.issue == nil else { return }
            loaded = estimate
            try await store.monitorRevision(key.generation)
        } catch {
            guard !Task.isCancelled, key == request else { return }
            loaded = nil
            PlanArchivePolicy.log.debug("Inspector estimate history unavailable or stale")
        }
    }
}
