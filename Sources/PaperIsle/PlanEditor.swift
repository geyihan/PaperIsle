import SwiftUI
import IsleCore
import IslePlanning
import OSLog

extension PlanArchivePolicy {
    static let savedWithNewInput = Problem("已保存提交时的内容。后续输入仍在当前窗口中，尚未保存。")
}

struct PlanForm {
    var item: PlanItem
    var project: String
    var tags = ""
    var reason = ""
    let projects: [PlanFacet]
    let labels: [PlanFacet]

    let requiresProject: Bool
    let projectLabels: PlanProjectLabels?

    init(_ item: PlanItem, choices: [PlanItem], catalogTags: [PlanFacet] = [],
         projectChoices: [PlanFacet]? = nil, requiresProject: Bool = false, projectLabels: PlanProjectLabels? = nil) {
        self.requiresProject = requiresProject
        self.projectLabels = projectLabels
        self.item = item
        project = item.project?.fullName ?? ""
        projects = projectChoices ?? PlanWorkflow.facets(choices, group: .project)
        labels = PlanWorkflow.facets(choices, group: .tag, catalogTags: catalogTags)
    }

    func hasChanges(since saved: PlanItem?) -> Bool {
        item != saved || project != (saved?.project?.fullName ?? "") ||
        !tags.isEmpty || !reason.isEmpty
    }

    func requiresMoveReason(since original: PlanItem?) -> Bool {
        guard let before = original?.planned else { return false }
        guard let after = item.planned else { return true }
        return !PlanPolicy.calendar.isDate(before, inSameDayAs: after)
    }

    // An in-progress completion can be undone in the form. Only a committed
    // occurrence (or the explicit skip action) locks the status picker.
    func repeatLocked(since original: PlanItem?) -> Bool {
        original?.closedLocalOccurrence == true || item.localRepeat?.skipped == true
    }

    func repeatStatusLocked(since original: PlanItem?) -> Bool {
        repeatLocked(since: original) || (original == nil && item.localRepeat != nil)
    }

    /// An unestimated task can already have reservations exceeding the maximum
    /// supported estimate. Leave it unestimated until its reservations fit.
    var estimateRange: ClosedRange<Int>? {
        let range = PlanCapacitySettings.estimatedRange
        let minimum = max(range.lowerBound, item.scheduledPartMinutes)
        guard minimum <= range.upperBound else { return nil }
        return minimum...range.upperBound
    }

    /// Capture editable fields at the click, not when a queued write starts.
    /// Directory choices can finish loading without invalidating typed input.
    @MainActor
    struct Submission {
        private let form: PlanForm
        private let picked: [EntryKey: CustomerWorkbenchDocuments.Revision]
        private let version: UUID
        private let enabled: Bool
        private let zone = TimeZone.current

        init(_ form: PlanForm, picked: [EntryKey: CustomerWorkbenchDocuments.Revision], model: Workspace) {
            self.form = form
            self.picked = picked
            version = model.plans.generation
            enabled = model.omniEnabled
        }

        func matches(_ live: PlanForm, picked choices: [EntryKey: CustomerWorkbenchDocuments.Revision]) -> Bool {
            form.item == live.item && picked == choices &&
                form.item.title.utf8.elementsEqual(live.item.title.utf8) &&
                form.item.note.utf8.elementsEqual(live.item.note.utf8) &&
                form.project.utf8.elementsEqual(live.project.utf8) &&
                form.tags.utf8.elementsEqual(live.tags.utf8) &&
                form.reason.utf8.elementsEqual(live.reason.utf8)
        }

        private func validate(_ model: Workspace) throws {
            try Task.checkCancellation()
            guard version == model.plans.generation, zone == .current, enabled == model.omniEnabled,
                  !model.inProgress, !model.omniWrites.busy else { throw PlanArchivePolicy.stale }
        }

        func persist(in model: Workspace, replacing original: PlanItem?,
                     prepare: ((PlanItem) throws -> PlanItem)? = nil,
                     verifyBeforeCommit: @MainActor () throws -> Void) async throws -> PlanItem {
            try validate(model)
            let (checked, next) = try form.validated(in: model, replacing: original, picked: picked, prepare: prepare)
            let store = model.plans
            try await store.saveFromUI(next, replacing: original, reason: form.reason, version: version) {
                try verifyBeforeCommit()
                try validate(model)
                // The creation sheet owns the selected document and its revision.
                if let prepare, try prepare(checked) != next { throw PlanArchivePolicy.stale }
                try model.validateMaterialChoices(next, picked: picked)
            }
            return store.items.first { $0.id == next.id } ?? next
        }
    }

    @MainActor
    func persist(in model: Workspace, replacing original: PlanItem?,
                 picked: [EntryKey: CustomerWorkbenchDocuments.Revision],
                 prepare: ((PlanItem) throws -> PlanItem)? = nil) throws -> PlanItem {
        let (_, next) = try validated(in: model, replacing: original, picked: picked, prepare: prepare)
        try model.plans.save(next, replacing: original, reason: reason)
        return model.plans.items.first { $0.id == next.id } ?? next
    }

    /// Both editors commit the same validated snapshot. The archive owns the
    /// normalized day, first scheduled day and move history.
    @MainActor
    private func validated(in model: Workspace, replacing original: PlanItem?,
                           picked: [EntryKey: CustomerWorkbenchDocuments.Revision],
                           prepare: ((PlanItem) throws -> PlanItem)?) throws -> (PlanItem, PlanItem) {
        let checked = try checked()
        let next = try prepare?(checked) ?? checked
        guard next.scheduleParts == original?.scheduleParts else { throw PlanArchivePolicy.editParts }
        guard next.workLog == original?.workLog, next.actualMinutes == original?.actualMinutes else {
            throw PlanArchivePolicy.editLog
        }
        let store = model.plans
        let catalog = model.omniEnabled ? store.catalog : nil
        if store.preferences.workScope.active {
            let work = try store.preferences.workScope.resolve(catalog: catalog)
            guard !work.unavailable else { throw PlanWorkScope.unavailable }
            guard work.includes(next), original.map(work.includes) ?? true else { throw PlanWorkScope.outside }
        }
        // The full editor can change the parent and the schedule together.
        // Resolve the proposed hierarchy, without blocking unrelated edits to a historical conflict.
        if let day = next.planned, day != original?.planned || next.plannedClock != original?.plannedClock ||
            next.due != original?.due || next.localParentID != original?.localParentID {
            let bounds: GanttDateBounds
            if next.origin == .omniFocus || next.localParentID != nil {
                let index = try GanttDateBounds.Index(timeBlocks: store.items, catalog: store.catalog)
                bounds = try index.resolve(next)
            } else {
                bounds = GanttDateBounds()
            }
            if next.scheduleParts != nil {
                try bounds.validateParts(for: next)
            } else {
                try bounds.validateTimeBlock(for: next, day: day, clock: next.plannedClock)
            }
        }
        if next.origin != .omniFocus {
            try store.preferences.checkEditedTags(next.tags, replacing: original?.tags ?? [], catalog: catalog)
        } else if !model.omniEnabled, next.materials != original?.materials {
            throw ExtensionPreferences.unavailable
        }
        try model.validateMaterialChoices(next, picked: picked)
        return (checked, next)
    }

    mutating func addTags() throws {
        guard tags.utf8.count <= PlanPolicy.maxTagsText * MemoryLayout<Unicode.Scalar>.size,
              tags.count <= PlanPolicy.maxTagsText, tags.rangeOfCharacter(from: PlanPolicy.singleLine) == nil else {
            throw Problem("标签输入过长或含控制字符。")
        }
        guard !tags.clean.isEmpty else { return }
        let parts = tags.components(separatedBy: PlanPolicy.tagSeparator)
        guard parts.count + item.tags.count <= PlanPolicy.maxTags else {
            throw Problem("每条计划最多 \(PlanPolicy.maxTags) 个标签。")
        }
        var next = item.tags
        for part in parts {
            let tag = try PlanWorkflow.facet(part, among: labels)
            guard !next.contains(where: { $0.id == tag.id }) else { throw Problem("该标签已选中。") }
            next.append(tag)
        }
        item.tags = next
        tags = ""
    }

    mutating func applySchedule(_ match: NaturalDateMatch, now: Date = .now) throws {
        guard match.hasStructuredFields, item.origin != .omniFocus else { throw PlanPolicy.invalid }
        guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
        var next = item
        next.title = match.cleanedTitle
        if let day = match.plannedDay { next.planned = day }
        if let clock = match.plannedClock {
            if next.planned == nil { next.planned = PlanPolicy.calendar.startOfDay(for: now) }
            next.plannedClock = clock
        }
        if let day = next.planned, let clock = next.plannedClock, clock.exactDate(on: day) == nil {
            throw PlanCapacitySettings.invalid
        }
        if let minutes = match.estimatedMinutes { next.estimatedMinutes = minutes }
        try PlanPolicy.validateDate(next.planned)
        item = next
    }

    func checked(now: Date = .now) throws -> PlanItem {
        var draft = self
        if draft.item.planned == nil {
            draft.item.plannedClock = nil
            draft.item.schedulePinned = nil
        }
        if item.origin != .omniFocus {
            try PlanPolicy.checkInput(item.title, "任务名称", limit: PlanPolicy.maxTitle)
            try draft.addTags()
            if project != (item.project?.fullName ?? "") {
                try PlanPolicy.checkInput(project, "项目", limit: PlanPolicy.maxFacet)
                draft.item.project = project.clean.isEmpty ? nil : try PlanWorkflow.facet(project, among: projects)
            }
            draft.item.title = item.title.clean
            if let completed = item.completed, completed > now { throw PlanWorkflow.pastCompletion }
        }
        if requiresProject {
            guard let chosen = draft.item.project, projects.contains(chosen) else { throw OmniWritePolicy.missingProject }
        }
        try draft.item.validate()
        return draft.item
    }
}

struct PlanEditor: View {
    private typealias Layout = PlannerLayout
    private typealias TreeUI = PlanOutlineUI
    private enum UI {
        static let noteHeight: CGFloat = 64
        static let titleLines = 3
        static let nextDay = 1
        static let estimateStep = 15
        static let initialDuration = 2
        static let clockWidth: CGFloat = 64
        static let clockFormat = "%02d"
        static let split = "分段排期"
        static let editParts = "在计划中心的任务详情中调整各时段。"
        static let noEstimate = "已排时长超过估时上限"
        static let actual = "实际用时"
        static let localLog = "仅本机记录"
        static func parts(_ count: Int, minutes: Int) -> String {
            "\(count) 段 · 已排 \(PlanTimeModel.formatMinutes(minutes))"
        }
        static func range(_ part: PlanSchedulePart) -> String {
            "\(part.day.formatted(Desktop.dateFormat))  \(part.clock.label)–\(part.endLabel)"
        }
        static let independent = "开启后单独安排日期，关闭后继续随上级。"
        static let externalPlan = "外部计划日 "
        static let revealBlocked = "还有未保存的复盘文字或排期，请先处理草稿再打开原文。"
        static let reveal = "打开原文"
        static let source = "来源"
        static let attach = "关联文档…"
        static let local = "仅保存在本机"
        static let saveFirst = "更改关联前，请先保存本机更改。"
        static let missing = "知识库未挂载或文档已移除"
        static let detach = "解除关联"
        static let noPrimary = "不设主目标"
        static let pendingGoal = "请先在原目标详情补全或放弃待处理的关联。"
        static let savedWithoutGoal = "任务已保存，目标归属未更新"
        static let retryGoal = "可到对应目标详情补全关联，无需重复保存任务。"
        static let reopenGoal = "请重新打开已保存的任务，核对并修改目标归属。"
        static let refreshGoal = "重新读取归属"
        static let confirmDetach = "解除任务与文档的本机关联？"
        static let detachNotice = "仅解除本机关联，保留原文和 OmniFocus 任务。若任务中已有回链，仍可打开文档，但无法再定位选区。"
    }
    @ObservedObject private var model: Workspace
    private let original: PlanItem?
    private let canReveal: Bool
    private let write: ((OmniEditTarget) -> Void)?
    private let navigate: ((PlanItem) -> Void)?
    private let creation: PlanLocalCreation?
    private let commit: (PlanItem?) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.planInsertion) private var insertion
    @UIState private var hierarchy: LocalTaskTree?
    @UIState private var choosingParent = false
    @FocusState private var focusName: Bool
    @UIState private var form: PlanForm
    @UIState private var parentPlan: OmniPlanSchedule?
    @UIState private var error: String?
    @UIState private var deletion = false
    @UIState private var confirmReveal = false
    @UIState private var documentPicker: TaskDocumentSnapshot?
    @UIState private var detachVersion: UUID?
    @UIState private var pickedMaterials = [EntryKey: CustomerWorkbenchDocuments.Revision]()
    private struct GoalSelection: Equatable {
        let revision: UUID
        let cycleID: UUID
        let originalID: UUID?
        var selectedID: UUID?
        var changed: Bool { selectedID != originalID }
    }

    private struct IncompleteSave {
        let item: PlanItem
        let notice: String
    }

    @UIState private var goalSelection: GoalSelection?
    @UIState private var incompleteSave: IncompleteSave?
    @UIState private var saving: Task<Void, Never>?

    init(model: Workspace, item: PlanItem, original: PlanItem?, canReveal: Bool = true,
         write: ((OmniEditTarget) -> Void)? = nil, navigate: ((PlanItem) -> Void)? = nil,
         creation: PlanLocalCreation? = nil, commit: @escaping (PlanItem?) -> Void) {
        self.model = model
        self.original = original
        self.canReveal = canReveal
        self.write = write
        self.navigate = navigate
        self.commit = commit
        self.creation = creation
        let catalogTags = model.omniEnabled ? model.plans.catalog?.tags : nil
        _form = State(initialValue: creation?.form ?? PlanForm(item, choices: model.plans.items, catalogTags: catalogTags ?? []))
    }

    private var item: PlanItem { form.item }
    private var remote: Bool { item.origin == .omniFocus }
    private var managesSource: Bool { remote && model.omniEnabled && write != nil && original != nil }
    private var canAttach: Bool {
        managesSource && item.key == nil && ExistingTaskLink.canAttach(item, catalog: model.plans.catalog)
    }
    private var unsaved: Bool { form.hasChanges(since: original) || goalSelection?.changed == true }
    private var changedDay: Bool { form.requiresMoveReason(since: original) }

    var body: some View {
        VStack(spacing: .zero) {
            if let creation {
                creation.header(form)
            } else {
                HStack {
                    Label(original == nil ? "加入计划" : "任务详情", systemImage: PlanPolicy.symbol)
                        .font(.title3.weight(.semibold))
                    Spacer()
                    Text(item.origin.label).font(.callout).foregroundStyle(Ink.secondary)
                }.padding(Layout.margin)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: creation == nil ? Layout.gap : MistLayout.interval) {
                    if remote, let write, model.omniEnabled, !item.missing, item.status != .cancelled {
                        field("OmniFocus") {
                            if model.omniRefresh.requiresRefresh {
                                Text(OmniWritePolicy.pending.message).foregroundStyle(Ink.secondary)
                            } else if let catalog = model.plans.catalog, catalog.supportsWriting, let id = item.remoteID {
                                if catalog.displayOnly?.contains(id) == true {
                                    Text(OmniWritePolicy.protectedTitle.message).foregroundStyle(Ink.secondary)
                                } else {
                                    Button("编辑并同步…") { write(.edit(item)) }
                                    if item.status != .done {
                                        Button("新建子任务…") { write(.child(item)) }
                                    }
                                    if unsaved {
                                        Text("请先保存本机更改").font(.callout).foregroundStyle(Ink.secondary)
                                    }
                                }
                            } else {
                                Text(OmniWritePolicy.refresh.message).foregroundStyle(Ink.secondary)
                            }
                        }.disabled(unsaved)
                        Divider()
                    }
                    field("任务名称") {
                        if remote { Text(verbatim: item.title).textSelection(.enabled) }
                        else { TextField("任务名称", text: $form.item.title).focused($focusName) }
                    }
                    if !remote, item.scheduleParts == nil {
                        PlanScheduleSuggestion(title: item.title) { match in
                            perform { try form.applySchedule(match) }
                        }
                        .disabled(item.moves.count >= PlanPolicy.maxMoves || form.repeatLocked(since: original))
                    }
                    if item.origin == .local, insertion != nil {
                        hierarchyControls.disabled(item.localRepeat != nil)
                    }
                    field("状态") {
                        if remote {
                            Text(item.missing ? "来源未找到" : item.status.label)
                            if item.status == .done {
                                Text(item.completed?.formatted(TaskPanelLayout.date) ?? "完成时间未知")
                                    .foregroundStyle(Ink.secondary)
                            }
                        } else {
                            Picker("任务状态", selection: Binding(get: { item.status }, set: { value in
                                perform { form.item = try PlanWorkflow.updating(item, status: value) }
                            })) {
                                ForEach(PlanStatus.allCases) { Text($0.label).tag($0) }
                            }.navigationSegments().disabled(form.repeatStatusLocked(since: original))
                        }
                        Spacer(minLength: MistLayout.gap)
                        Toggle("临时工作", isOn: $form.item.extra).fixedSize().help("完成后单独统计，不计入计划完成率。")
                    }
                    if let original, !item.missing, (remote && model.omniEnabled) ||
                        (item.origin == .local && insertion != nil) {
                        OmniTaskFamilyView(store: model.plans, item: original, unsaved: unsaved, navigate: navigate,
                                           parentPlan: $parentPlan)
                    }
                    if !remote && item.status == .done {
                        field("实际完成") {
                            if item.completed != nil {
                                datePicker($form.item.completed, time: true)
                                    .disabled(form.repeatLocked(since: original))
                            } else {
                                Text("原文未记录时间").foregroundStyle(Ink.secondary)
                                Button("补录时间") { form.item.completed = .now }
                            }
                        }
                    }
                    if let parts = item.scheduleParts {
                        segmentSummary(parts)
                    } else {
                        singleSchedule
                        LocalRepeatEditor(item: $form.item, original: original,
                                          hasFamily: hasLocalFamily || (original != nil && hierarchy == nil))
                    }
                    field("截止时间") {
                        if remote {
                            Text(item.due?.formatted(TaskPanelLayout.date) ?? "无截止时间")
                        } else {
                            Toggle("设置截止时间", isOn: Binding(get: { item.due != nil }, set: {
                                form.item.due = $0 ? (original?.due ?? TaskPanelLayout.defaultDue) : nil
                            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                            if item.due != nil { datePicker($form.item.due, time: true) }
                            else { Text("不设置").foregroundStyle(Ink.secondary) }
                        }
                    }
                    if item.scheduleParts == nil, CalendarBusyFeed.enabled,
                       let range = try? MeetingSchedule.interval(for: item,
                           catalog: model.omniEnabled ? model.plans.catalog : nil,
                           settings: model.plans.preferences.effectiveCapacity) {
                        MeetingWarningLabel(interval: range)
                    }
                    field("预计时长") {
                        if remote {
                            if let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: model.omniEnabled ? model.plans.catalog : nil) {
                                Text(PlanTimeModel.formatMinutes(minutes)).monospacedDigit()
                            } else {
                                Text("未设置").foregroundStyle(Ink.secondary)
                            }
                            if let deferAt = PlanTimeModel.deferDate(for: item, catalog: model.omniEnabled ? model.plans.catalog : nil) {
                                Text("· 推迟至 \(deferAt.formatted(TaskPanelLayout.date))")
                                    .font(.callout).foregroundStyle(Ink.secondary)
                            }
                        } else if let range = form.estimateRange {
                            Toggle("设置预计时长", isOn: Binding(get: { item.estimatedMinutes != nil }, set: { enabled in
                                let initial = original?.estimatedMinutes ?? model.plans.preferences.effectiveCapacity.defaultBlockMinutes
                                form.item.estimatedMinutes = enabled ? max(range.lowerBound, initial) : nil
                            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                            if let minutes = item.estimatedMinutes {
                                Stepper(value: Binding(
                                    get: { minutes },
                                    set: { form.item.estimatedMinutes = min(range.upperBound, max(range.lowerBound, $0)) }
                                ), in: range, step: UI.estimateStep) {
                                    Text(PlanTimeModel.formatMinutes(minutes)).monospacedDigit()
                                }
                                ForEach(PlanCapacitySettings.blockChoices, id: \.self) { preset in
                                    Button(PlanTimeModel.formatMinutes(preset)) { form.item.estimatedMinutes = preset }
                                        .buttonStyle(.borderless)
                                        .foregroundStyle(minutes == preset ? Ink.accent : Ink.secondary)
                                        .disabled(!range.contains(preset))
                                }
                            } else {
                                Text("未估时").foregroundStyle(Ink.secondary)
                            }
                        } else {
                            Text(UI.noEstimate).foregroundStyle(Ink.secondary)
                        }
                    }
                    if item.actualSeconds > .zero {
                        field(UI.actual) {
                            Text(PlanWorkFormat.duration(item.actualSeconds)).monospacedDigit().foregroundStyle(Ink.accent)
                            Text(UI.localLog).font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }
                    if item.scheduleParts == nil { ganttDuration }
                    Divider()
                    classifications
                    goalAssociationField
                    if let creation {
                        creation.source
                    } else {
                        source
                        TaskMaterialsView(model: model, item: $form.item, picked: $pickedMaterials,
                                          canReveal: canReveal && !unsaved, canEdit: !remote || model.omniEnabled)
                    }
                    field("本机备注") {
                        TextEditor(text: $form.item.note)
                            .scrollContentBackground(.hidden)
                            .padding(MistLayout.verticalInset).frame(height: UI.noteHeight)
                            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
                    }
                    history
                }
                .textFieldStyle(.roundedBorder).padding(Layout.margin)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
            Divider()
            HStack(spacing: MistLayout.interval) {
                if let original, original.origin != .omniFocus {
                    Button("移除", role: .destructive) { deletion = true }
                }
                Text(error ?? hint).font(.callout).foregroundStyle(error == nil ? Ink.secondary : Color.red)
                    .lineLimit(UI.titleLines).help(error ?? hint)
                Spacer(minLength: .zero)
                Button(Layout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if item.origin == .local, insertion != nil {
                    Menu(TreeUI.menu) {
                        Button(PlanInsertion.child.saveTitle) { save(then: .child) }
                            .disabled(!LocalTaskTree.canAddChild(to: item))
                        Button(PlanInsertion.sibling.saveTitle) { save(then: .sibling) }
                    }.menuStyle(.borderlessButton).fixedSize().disabled(cannotSave)
                }
                Button(remote || creation != nil ? PlanCreationUI.localSave : "保存") {
                    save(then: nil)
                }.mistPrimaryAction().disabled(cannotSave)
            }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
        }
        .frame(width: Desktop.sheetWidth, height: Layout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled()
        .disabled(saving != nil || incompleteSave != nil)
        .alert(UI.savedWithoutGoal, isPresented: Binding(
            get: { incompleteSave != nil },
            set: { if !$0 { incompleteSave = nil } }
        ), presenting: incompleteSave) { partial in
            Button("完成") { commit(partial.item) }
        } message: { partial in
            Text(partial.notice)
        }
        .onDisappear { saving?.cancel() }
        .onAppear {
            focusName = original == nil
            if goalSelection == nil { loadGoalSelection() }
        }
        .task(id: model.plans.generation) { await loadHierarchy() }
        .alert("放弃未保存的计划更改并打开原文？", isPresented: $confirmReveal) {
            Button(Layout.cancel, role: .cancel) {}
            Button("放弃更改并打开", role: .destructive) { perform { try model.revealPlan(item) } }
        }
        .confirmationDialog("移除本机计划？", isPresented: $deletion, titleVisibility: .visible) {
            Button("移除计划", role: .destructive) {
                guard let original else { return }
                perform {
                    try model.plans.remove(original)
                    commit(nil)
                }
            }
            Button(Layout.cancel, role: .cancel) {}
        } message: { Text(TreeUI.remove) }
        .confirmationDialog(UI.confirmDetach, isPresented: Binding(get: { detachVersion != nil },
                            set: { if !$0 { detachVersion = nil } }), titleVisibility: .visible,
                            presenting: detachVersion) { version in
            Button(UI.detach, role: .destructive) {
                perform {
                    guard managesSource, !unsaved, item.key != nil else { throw PlanArchivePolicy.stale }
                    commit(try model.detachTaskDocument(item, version: version))
                }
            }
            Button(Layout.cancel, role: .cancel) {}
        } message: { _ in Text(UI.detachNotice) }
    }

    private func segmentSummary(_ parts: [PlanSchedulePart]) -> some View {
        field(UI.split) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                DisclosureGroup(UI.parts(parts.count, minutes: item.scheduledPartMinutes)) {
                    ForEach(parts) { part in
                        Text(UI.range(part)).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Text(UI.editParts).font(.callout).foregroundStyle(Ink.secondary)
            }
        }
    }

    @ViewBuilder private var singleSchedule: some View {
        field("计划日") {
            Toggle("安排日期", isOn: Binding(get: { item.planned != nil }, set: { enabled in
                if !enabled {
                    form.item.plannedClock = nil
                    form.item.schedulePinned = nil
                }
                form.item.planned = enabled ? (original?.planned ?? parentPlan?.day ?? Layout.calendar.startOfDay(for: .now)) : nil
            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                .disabled(item.localRepeat != nil)
            if item.planned != nil {
                datePicker($form.item.planned, time: false)
                Button("今天") { form.item.planned = Layout.calendar.startOfDay(for: .now) }
                Button("明天") { form.item.planned = Layout.calendar.date(byAdding: .day, value: UI.nextDay, to: .now) }
            } else if let parentPlan {
                Text(parentPlan.fullLabel).foregroundStyle(Ink.secondary).help(UI.independent)
            } else { Text(PlanScope.unscheduled.rawValue).foregroundStyle(Ink.secondary) }
        }
        .disabled(item.moves.count >= PlanPolicy.maxMoves || form.repeatLocked(since: original))
        if item.moves.count >= PlanPolicy.maxMoves {
            Text(PlanArchivePolicy.historyFull.message).font(.callout).foregroundStyle(Ink.secondary)
        }
        if item.planned != nil {
            field("计划时刻") {
                Toggle("设置具体时刻", isOn: Binding(
                    get: { item.plannedClock != nil },
                    set: { enabled in
                        form.item.plannedClock = enabled
                            ? (original?.plannedClock ?? model.plans.preferences.effectiveCapacity.workdayStart)
                            : nil
                    }
                )).toggleStyle(.switch).labelsHidden().controlSize(.small)
                if let clock = item.plannedClock {
                    Picker("时", selection: Binding(
                        get: { clock.hour },
                        set: { form.item.plannedClock = PlanClock(hour: $0, minute: clock.minute) }
                    )) {
                        ForEach(Int.zero...PlanClock.maxHour, id: \.self) { h in Text(String(format: UI.clockFormat, h)).tag(h) }
                    }.labelsHidden().frame(width: UI.clockWidth)
                    Text(":")
                    Picker("分", selection: Binding(
                        get: { clock.minute },
                        set: { form.item.plannedClock = PlanClock(hour: clock.hour, minute: $0) }
                    )) {
                        ForEach(Int.zero...PlanClock.maxMinute, id: \.self) { m in
                            Text(String(format: UI.clockFormat, m)).tag(m)
                        }
                    }.labelsHidden().frame(width: UI.clockWidth)
                } else {
                    Text("未定时刻").foregroundStyle(Ink.secondary)
                }
            }.disabled(form.repeatLocked(since: original))
        }
        if changedDay {
            field("改期原因") {
                TextField("记录改期原因，复盘时可查看", text: $form.reason)
            }
        }
    }

    private var ganttDuration: some View {
        field("甘特工期") {
            Toggle("显式天数", isOn: Binding(
                get: { item.durationDays != nil },
                set: { enabled in
                    form.item.durationDays = enabled ? (original?.durationDays ?? UI.initialDuration) : nil
                    if enabled { form.item.milestone = nil }
                }
            )).toggleStyle(.switch).labelsHidden().controlSize(.small)
            if let days = item.durationDays {
                Stepper(value: Binding(
                    get: { days },
                    set: { value in
                        let range = PlanCapacitySettings.durationDaysRange
                        form.item.durationDays = min(range.upperBound, max(range.lowerBound, value))
                    }
                ), in: PlanCapacitySettings.durationDaysRange) {
                    Text("\(days) 天").monospacedDigit()
                }
            } else {
                Text("按预计时长或 1 天推导").font(.callout).foregroundStyle(Ink.secondary)
            }
            if !remote {
                Spacer(minLength: MistLayout.gap)
                Toggle("里程碑", isOn: Binding(
                    get: { item.milestone == true },
                    set: { enabled in
                        form.item.milestone = enabled ? true : nil
                        if enabled { form.item.durationDays = nil }
                    }
                )).toggleStyle(.checkbox).fixedSize()
            }
        }
    }

    private var cannotSave: Bool {
        item.title.clean.isEmpty || (form.requiresProject && item.project == nil) ||
            (changedDay && form.reason.clean.isEmpty)
    }

    private func save(then kind: PlanInsertion?) {
        guard saving == nil, incompleteSave == nil else { return }
        let selection = goalSelection
        let taskAtSubmit = item
        let submission = PlanForm.Submission(form, picked: pickedMaterials, model: model)
        error = nil
        saving = Task { @MainActor in
            defer { saving = nil }
            do {
                try validateGoalChange(selection, item: taskAtSubmit)
                let saved = try await submission.persist(in: model, replacing: original, prepare: creation?.prepare) {
                    guard selection == goalSelection, submission.matches(form, picked: pickedMaterials) else {
                        throw PlanArchivePolicy.stale
                    }
                    try validateGoalChange(selection, item: taskAtSubmit)
                }
                guard !Task.isCancelled else { return }
                guard submission.matches(form, picked: pickedMaterials) else { throw PlanArchivePolicy.savedWithNewInput }
                if let selection, selection.changed {
                    guard finishGoalChange(selection, saved: saved, submitted: taskAtSubmit) else { return }
                }
                commit(saved)
                if let kind { insertion?.submit(saved, kind) }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor private func loadHierarchy() async {
        guard item.origin == .local, insertion != nil || original != nil else { return }
        let version = model.plans.generation, items = model.plans.items
        let worker = Task.detached(priority: .userInitiated) { try LocalTaskTree(items) }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard version == model.plans.generation, !Task.isCancelled else { return }
            hierarchy = result
        } catch is CancellationError {} catch {
            guard version == model.plans.generation, !Task.isCancelled else { return }
            hierarchy = nil
            self.error = TreeUI.unavailable
        }
    }

    private var hasLocalFamily: Bool {
        item.origin == .local && (item.localParentID != nil || hierarchy?.children[item.id] != nil)
    }

    @ViewBuilder private var hierarchyControls: some View {
        field(TreeUI.parent) {
            if let tree = hierarchy {
                let path = item.localParentID.map { tree.path(to: $0) } ?? TreeUI.root
                let parent = item.localParentID.flatMap { tree.records[$0] }
                Button { choosingParent = true } label: {
                    Label(path, systemImage: parent == nil ? TreeUI.rootSymbol : TreeUI.childSymbol)
                        .lineLimit(TreeUI.lines).truncationMode(.middle)
                }
                .help(path).accessibilityLabel(TreeUI.reparent).accessibilityValue(path)
                .disabled(form.project != (item.project?.fullName ?? ""))
                .popover(isPresented: $choosingParent) {
                    LocalParentPicker(tree: tree, item: item) { id in
                        choosingParent = false
                        form.item.localParentID = id
                    }
                }
                if let parent {
                    if let grandparent = parent.localParentID {
                        Button(TreeUI.moveUp) { form.item.localParentID = grandparent }
                    }
                    Button(TreeUI.clear) { form.item.localParentID = nil }
                }
                Spacer(minLength: .zero)
                if let original, let insertion, LocalTaskTree.open(original.status) {
                    Button(PlanInsertion.child.title) { insertion.submit(original, .child) }
                        .disabled(unsaved)
                }
            } else { ProgressView().controlSize(.mini) }
        }
    }

    private var hint: String {
        if form.requiresProject && item.project == nil { return OmniWritePolicy.missingProject.message }
        if creation != nil { return PlanCreationUI.localHint }
        return switch item.origin {
        case .omniFocus: "只修改本机排期、临时标记和备注。外部计划日变化时跟随更新。"
        case .markdown: "本机独立跟踪进度。勾选和改期不会改写 Markdown 原文。"
        case .local: "临时工作的完成量单列，不计入计划完成率。"
        }
    }

    @ViewBuilder private var classifications: some View {
        field("项目") {
            if remote || hasLocalFamily {
                Text(verbatim: item.project?.fullName ?? "无项目").lineLimit(TreeUI.lines).truncationMode(.middle)
                    .help(hasLocalFamily ? TreeUI.locked : (item.project?.fullName ?? ""))
            } else {
                if form.requiresProject {
                    let label = item.project.map { form.projectLabels?.fullLabel(for: $0) ?? $0.fullName }
                    Text(verbatim: label ?? PlanCreationUI.selectProject)
                        .lineLimit(PlanCreationUI.lines).truncationMode(.middle).help(label ?? PlanCreationUI.selectProject)
                    Spacer(minLength: .zero)
                } else {
                    TextField("输入项目或从已有项目选择", text: $form.project)
                }
                choose(.project).disabled(form.projects.isEmpty)
            }
        }
        if !remote {
            field("标签") {
                TextField("中英文逗号分隔，保存时自动添加", text: $form.tags)
                    .onSubmit { perform { try form.addTags() } }
                IconButton("plus", "添加标签") { perform { try form.addTags() } }.disabled(form.tags.clean.isEmpty)
                choose(.tag).disabled(form.labels.isEmpty)
            }
        }
        if !item.tags.isEmpty || remote {
            field(remote ? "标签" : "已选") {
                if item.tags.isEmpty { Text("无标签") }
                else {
                    VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                        ForEach(item.tags) { tag in
                            HStack(spacing: MistLayout.gap) {
                                Image(systemName: "tag").foregroundStyle(Ink.accent)
                                Text(verbatim: tag.fullName).lineLimit(2).help(tag.fullName)
                                if !remote {
                                    Button { form.item.tags.removeAll { $0.id == tag.id } } label: {
                                        Image(systemName: "xmark.circle.fill")
                                    }.buttonStyle(.plain).accessibilityLabel("移除标签 " + tag.name)
                                }
                            }.font(.callout)
                        }
                    }
                }
            }
        }
    }

    private func loadGoalSelection() {
        if creation?.fixedGoal == true {
            goalSelection = nil
            return
        }
        let store = model.goals
        guard store.issue == nil, store.hasPersistedArchive,
              let cycle = store.activeCycle ?? store.draftCycles.first else {
            goalSelection = nil
            return
        }
        let primary = original.flatMap { old in
            store.links(for: cycle.id).first {
                $0.isPrimaryGoal && $0.reviewIdentity == old.reviewIdentity && $0.origin == GoalStore.sourceOrigin(for: old.origin)
            }?.goalID
        }
        goalSelection = GoalSelection(
            revision: store.generation, cycleID: cycle.id, originalID: primary, selectedID: primary
        )
    }

    /// An unchanged picker must never rewrite a link or block an ordinary plan edit.
    private func validateGoalChange(_ selection: GoalSelection?, item: PlanItem) throws {
        guard let selection, selection.changed else { return }
        let store = model.goals
        guard store.issue == nil, store.generation == selection.revision,
              let cycle = store.cycles.first(where: { $0.id == selection.cycleID }),
              cycle.status == .draft || cycle.effectiveStatus(at: .now) == .active else {
            throw GoalCyclePolicy.archiveStale
        }
        let enabled = model.omniEnabled
        let scope = try model.plans.preferences.workScope.resolve(catalog: enabled ? model.plans.catalog : nil)
        guard !item.missing, !scope.unavailable, GoalTaskAccess.allows(
            item, scope: scope, omniEnabled: enabled, mountedLibraryIDs: Set(model.shelves.map(\.id))
        ) else { throw PlanWorkScope.outside }
        if let id = selection.selectedID {
            guard store.goals(in: cycle.id).contains(where: { $0.id == id && $0.status == .active }) else {
                throw GoalCyclePolicy.archiveStale
            }
            guard store.pendingReceipt?.needsLinkRetry != true else { throw Problem(UI.pendingGoal) }
        }
    }

    /// Recover the relationship step without resubmitting an already-persisted task.
    private func finishGoalChange(_ selection: GoalSelection, saved: PlanItem, submitted: PlanItem) -> Bool {
        do {
            guard saved.origin == submitted.origin, saved.reviewIdentity == submitted.reviewIdentity else {
                throw PlanArchivePolicy.stale
            }
            try validateGoalChange(selection, item: saved)
            try model.goals.setPrimaryGoal(
                for: saved, cycleID: selection.cycleID, goalID: selection.selectedID, expectedRevision: selection.revision
            )
            return true
        } catch {
            var notice = UI.reopenGoal
            if let goalID = selection.selectedID,
               saved.origin == submitted.origin, saved.reviewIdentity == submitted.reviewIdentity,
               GoalTaskAccess.visibleItems(model: model, store: model.plans).contains(saved) {
                do {
                    try model.goals.retainPendingTaskLink(saved, toGoal: goalID, in: model.plans)
                    notice = UI.retryGoal
                } catch {
                    GoalArchivePolicy.log.error("Plan saved but goal link recovery receipt could not be recorded")
                }
            }
            GoalArchivePolicy.log.error("Plan saved but primary goal link change failed")
            incompleteSave = IncompleteSave(item: saved, notice: error.localizedDescription + "\n" + notice)
            return false
        }
    }

    private var allowsGoalAssociation: Bool {
        let plans = model.plans
        let enabled = model.omniEnabled
        guard plans.issue == nil, !item.missing,
              let scope = try? plans.preferences.workScope.resolve(catalog: enabled ? plans.catalog : nil),
              !scope.unavailable else { return false }
        // New tasks may still be choosing a project. Validate the completed form before writing.
        if original == nil { return true }
        return GoalTaskAccess.allows(item, scope: scope, omniEnabled: enabled,
                                     mountedLibraryIDs: Set(model.shelves.map(\.id)))
    }

    @ViewBuilder private var goalAssociationField: some View {
        if let selection = goalSelection, allowsGoalAssociation {
            let store = model.goals
            let choices = store.goals(in: selection.cycleID).filter { $0.status == .active || $0.id == selection.originalID }
            if selection.revision != store.generation || store.issue != nil {
                field(GoalsUI.cycleGoalLabel) {
                    Button(UI.refreshGoal) { loadGoalSelection() }
                }
            } else if !choices.isEmpty {
                field(GoalsUI.cycleGoalLabel) {
                    Picker(GoalsUI.cycleGoalLabel, selection: Binding<UUID?>(
                        get: { selection.selectedID }, set: { goalSelection?.selectedID = $0 }
                    )) {
                        Text(UI.noPrimary).tag(Optional<UUID>.none)
                        ForEach(choices) { goal in
                            Text(verbatim: goal.title).tag(Optional(goal.id))
                        }
                    }.labelsHidden()
                }
            }
        }
    }

    @ViewBuilder private var source: some View {
        if let key = item.key {
            field(UI.source) {
                let library = model.shelves.first { $0.id == key.library }
                let doc = library?.library.documents.first { $0.id == key.document }
                let label = [library?.displayName ?? item.libraryName, doc?.title ?? item.anchor?.documentTitle]
                    .compactMap { $0 }.joined(separator: PlanPolicy.separator)
                Text(verbatim: doc == nil ? UI.missing : label)
                    .lineLimit(2).truncationMode(.middle).help(label.isEmpty ? UI.missing : label)
                Spacer()
                Button(UI.reveal) {
                    if unsaved { confirmReveal = true }
                    else { perform { try model.revealPlan(item) } }
                }.disabled(doc == nil || !canReveal).help(doc == nil ? UI.missing : (canReveal ? UI.reveal : UI.revealBlocked))
                if managesSource {
                    Button(UI.detach) { detachVersion = model.plans.generation }
                        .disabled(unsaved).help(unsaved ? UI.saveFirst : UI.detachNotice)
                }
            }
            if managesSource && unsaved { Text(UI.saveFirst).font(.callout).foregroundStyle(Ink.secondary) }
            if !canReveal { Text(UI.revealBlocked).font(.callout).foregroundStyle(Ink.secondary) }
            if let text = item.anchor?.quote ?? item.markdown?.text {
                Text(verbatim: text).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(UI.titleLines).textSelection(.enabled)
            }
        } else if canAttach {
            field(UI.source) {
                Button(UI.attach) {
                    error = nil
                    documentPicker = TaskDocumentSnapshot(version: model.plans.generation, shelves: model.shelves,
                                                          state: model.local, indexes: model.indexes)
                }
                .disabled(unsaved || model.inProgress)
                .popover(item: $documentPicker) { snapshot in
                    TaskDocumentPicker(snapshot: snapshot, close: { documentPicker = nil }) { target in
                        guard canAttach, !unsaved else { throw PlanArchivePolicy.stale }
                        let entry = try snapshot.resolve(target, in: model.shelves)
                        let updated = try model.attachExistingTask(item, to: entry, version: snapshot.version)
                        documentPicker = nil
                        commit(updated)
                    }
                }
                Text(unsaved ? UI.saveFirst : UI.local).font(.callout).foregroundStyle(Ink.secondary)
            }
        }
        if remote && model.omniEnabled {
            field("外部任务") {
                Button("在 OmniFocus 打开") {
                    Task {
                        do { try await model.openOmni(item) }
                        catch let failure { error = failure.localizedDescription }
                    }
                }.disabled(item.missing)
                AwaitButton(model: model, item: item) { commit($0) }.disabled(unsaved)
                OmniActionControl(model: model, item: item) { commit($0) }.disabled(unsaved)
                if let date = item.remotePlan {
                    let exact = item.remoteID.flatMap { model.plans.catalog?.plannedDates?[$0] }
                    Text(UI.externalPlan + OmniPlanSchedule.own(day: date, external: date, instant: exact).label)
                }
            }
        }
    }

    @ViewBuilder private var history: some View {
        if !item.moves.isEmpty {
            Divider()
            Text("改期记录").font(.headline)
            LazyVStack(alignment: .leading, spacing: Layout.gap) {
                ForEach(item.moves.indices.reversed(), id: \.self) { index in
                    let move = item.moves[index]
                    HStack(alignment: .top) {
                        Text(dateLabel(move.from) + " → " + dateLabel(move.to)).fixedSize()
                        Text(verbatim: move.reason).frame(maxWidth: .infinity, alignment: .leading)
                        Text(move.at.formatted(TaskPanelLayout.date)).foregroundStyle(Ink.secondary)
                    }.font(.callout)
                }
            }
        }
    }

    private func dateLabel(_ date: Date?) -> String { date?.formatted(Desktop.dateFormat) ?? "未排期" }

    private func datePicker(_ date: Binding<Date?>, time: Bool) -> some View {
        DatePicker("日期", selection: Binding(get: { date.wrappedValue ?? .now }, set: { date.wrappedValue = $0 }),
                   in: PlanPolicy.earliest...PlanPolicy.latest,
                   displayedComponents: time ? [.date, .hourAndMinute] : [.date])
            .labelsHidden().fixedSize()
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: MistLayout.interval) {
            Text(label).frame(width: Layout.fieldWidth, alignment: .leading).foregroundStyle(Ink.secondary)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choose(_ group: PlanGroup) -> some View {
        PlanFacetButton(model: model, form: $form, group: group, error: $error)
    }

    private func perform(_ operation: () throws -> Void) {
        error = nil
        do { try operation() } catch let failure { error = failure.localizedDescription }
    }
}

struct PlanFacetButton: View {
    private enum UI {
        static let panelWidth: CGFloat = 350
        static let optionsHeight: CGFloat = 252
    }
    @ObservedObject var model: Workspace
    @Binding var form: PlanForm
    let group: PlanGroup
    @Binding var error: String?
    @UIState private var showing = false
    @UIState private var query = ""

    var body: some View {
        Button("选择…") { query = ""; showing = true }
            .popover(isPresented: $showing) {
                VStack(alignment: .leading) {
                    TextField("搜索" + group.label + "或上级路径", text: $query)
                        .textFieldStyle(.roundedBorder)
                    let list = group == .project ? form.projects : form.labels
                    let search = String(query.prefix(Policy.maxQuery)).clean
                    let matches = search.isEmpty ? list : list.filter {
                        $0.fullName.localizedCaseInsensitiveContains(search)
                    }
                    let choices = group == .tag || form.requiresProject ? matches : Array(matches.prefix(PlanWorkflow.maxChoices))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                            ForEach(choices) { choice in
                                Button {
                                    if group == .project {
                                        form.project = choice.fullName
                                        form.item.project = choice
                                    } else if !form.item.tags.contains(where: { $0.id == choice.id }) {
                                        let previous = form.item.tags.map(\.id)
                                        if model.omniEnabled, let catalog = model.plans.catalog {
                                            let next = Set(catalog.selectingTag(previous + [choice.id], replacing: previous))
                                            guard next.contains(choice.id) else {
                                                error = OmniWritePolicy.invalidChoice.localizedDescription
                                                showing = false
                                                return
                                            }
                                            form.item.tags.removeAll { !next.contains($0.id) }
                                        }
                                        form.item.tags.append(choice)
                                    }
                                    showing = false
                                } label: {
                                    let name = group == .project ? form.projectLabels?.fullLabel(for: choice) : nil
                                    Text(verbatim: name ?? choice.fullName).lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, MistLayout.verticalInset).contentShape(Rectangle())
                                }.buttonStyle(.plain).help(choice.fullName)
                            }
                        }
                    }
                }.padding(PlannerLayout.margin).frame(width: UI.panelWidth, height: UI.optionsHeight)
            }
    }
}
