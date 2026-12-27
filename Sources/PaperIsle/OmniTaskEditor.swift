import SwiftUI
import IsleCore

private enum OmniEditorUI {
    static let add = "新建任务", child = "新建子任务", edit = "编辑任务"
    static let submit = "写入 OmniFocus", saving = "正在写入并核对…", close = "关闭"
    static let confirmation = "确认写入 OmniFocus？"
    static let detail = "仅提交这项任务的更改，然后读取最新的项目、标签和任务。本机备注与复盘不会发送。"
    static let hint = "确认后写入 OmniFocus 并刷新计划。"
    static let local = "本机排期与外部计划日不同。这里显示 OmniFocus 的时间，修改外部计划日后本机将跟随更新。"
    static let group = "这里可修改父任务的名称、标签和时间。完成或重开请点列表中的圆圈，移动请在 OmniFocus 中操作。"
    static let repeating = "请点列表中的圆圈完成本次重复。历史实例仅供查看。"
    static let recurring = "请在列表中勾选，完成当次重复。"
    static let inheritedChild = "此子任务随上级重复。新建后可在列表勾选完成。"
    static let inheritedPlan = "计划时间跟随 OmniFocus 上级任务。打开开关可单独设置这项任务的计划时间。"
    static let recurrence = "重复", removed = "移除重复规则，保留当前日期。"
    static let preserve = "保留 OmniFocus 中的原重复规则。"
    static let anchor = "重复基准", line = "\n", separator = " · "
    static let task = "任务名称", project = "项目", parent = "父任务", tags = "标签"
    static let planned = "计划时间"
    static let status = "状态", done = "已完成"
    static let none = "不设置", root = "无父任务", select = "选择父任务", query = "在当前项目或收件箱内搜索"
    static let empty = "当前范围没有可选的父任务"
    static let parentIcon = "arrow.turn.down.right", chevron = "chevron.up.chevron.down", check = "checkmark"
    static let popover = CGSize(width: 380, height: 300)
    static let titleHeight: CGFloat = 36
    static let lines = 3
}

/// The external editor has no access to the local form's mutable draft.
/// Dismissal, timer ticks, and a lost receipt never send a second mutation.
struct OmniTaskEditor: View {
    private typealias UI = OmniEditorUI
    private typealias Layout = PlannerLayout
    let model: Workspace
    @ObservedObject private var sync: OmniRefreshController
    let finish: (OmniWriteback.Outcome) -> Void
    private let writer: OmniTaskWriter
    private let reader: OmniPlanReader
    private let creationHeader: ((OmniEditDraft) -> AnyView)?
    private let creationSource: AnyView?
    private let sequential: Bool
    private let mode: ExecutionBatch.Mode?
    private let creationCheck: ((OmniTaskValues) throws -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.planInsertion) private var insertion
    @UIState private var nextInsertion: PlanInsertion?
    @UIState private var form: OmniEditDraft
    @UIState private var choosing = false
    @UIState private var confirming = false
    @UIState private var saving = false
    @UIState private var problem: String?
    @UIState private var unconfirmed: String?

    init(model: Workspace, draft: OmniEditDraft, writer: OmniTaskWriter = OmniTaskWriter(),
         reader: OmniPlanReader = OmniPlanReader(), creationHeader: ((OmniEditDraft) -> AnyView)? = nil,
         creationSource: AnyView? = nil, sequential: Bool = false, mode: ExecutionBatch.Mode? = nil,
         creationCheck: ((OmniTaskValues) throws -> Void)? = nil,
         finish: @escaping (OmniWriteback.Outcome) -> Void) {
        self.model = model
        self.sync = model.omniRefresh
        self.finish = finish
        self.writer = writer
        self.reader = reader
        self.creationHeader = creationHeader
        self.sequential = sequential
        self.mode = mode
        self.creationSource = creationSource
        self.creationCheck = creationCheck
        _form = State(initialValue: draft)
    }

    private var statusOnly: Bool { mode == .complete || mode == .reopen }

    private var title: String {
        if form.id != nil { return UI.edit }
        return form.values.parentID == nil ? UI.add : UI.child
    }

    private var project: Binding<[String]> {
        Binding(get: { form.values.projectID.map { [$0] } ?? [] }, set: { form.selectProject($0.first) })
    }

    private var statusNotice: String? {
        if form.isHistorical { return OmniCompletionAccess.history.message }
        if form.id == nil && form.inheritsRecurrence {
            return form.values.completed ? OmniWritePolicy.openChild.message : UI.inheritedChild
        }
        if form.values.recurrence != nil { return UI.recurring }
        if form.recurrenceChanged { return UI.removed }
        if form.isRepeating || form.inheritsRecurrence { return UI.repeating }
        return form.hasChildren ? UI.group : nil
    }

    private var confirmation: String {
        var lines = [form.values.title]
        if form.id == nil {
            let destination = OmniFacetList.projectLabel(form.values.projectID, in: form.projects, required: form.requiresProject,
                                                         labels: form.projectLabels)
            let planned = form.values.planned.map { PlanReport.Format.date($0, time: true) }
                ?? form.inheritedSchedule?.fullLabel ?? PlanScope.unscheduled.rawValue
            lines.append(UI.project + UI.separator + destination)
            if let parent = form.parentTitle { lines.append(UI.parent + UI.separator + parent) }
            lines.append(UI.planned + UI.separator + planned)
        }
        if let mode {
            lines.append(mode.rawValue + UI.separator + OmniFacetList.projectLabel(form.values.projectID, in: form.projects,
                        required: form.requiresProject, labels: form.projectLabels))
        }
        if form.before?.estimatedMinutes != form.values.estimatedMinutes {
            lines.append("预计时长" + UI.separator + (form.values.estimatedMinutes.map { PlanTimeModel.formatMinutes($0) } ?? "清除"))
        }
        if (form.before?.flagged ?? false) != (form.values.flagged ?? false) {
            lines.append(form.values.flagged == true ? "标星" : "取消标星")
        }
        if let rule = form.values.recurrence {
            lines.append(rule.summary)
            let date = rule.anchor == .planned ? form.values.planned : form.values.due
            if let date { lines.append(rule.anchor.label + UI.separator + date.formatted(TaskPanelLayout.date)) }
        } else if form.recurrenceChanged {
            lines.append(UI.removed)
        } else if form.isRepeating || form.inheritsRecurrence {
            lines.append(UI.preserve)
        }
        lines.append(UI.detail)
        return lines.joined(separator: UI.line)
    }

    private var canSend: Bool {
        !sync.requiresRefresh && !form.isHistorical && !saving && unconfirmed == nil &&
            !form.needsProjectSelection && form.changed && !form.values.title.clean.isEmpty
    }

    var body: some View {
        VStack(spacing: .zero) {
            if let creationHeader {
                creationHeader(form).disabled(saving || unconfirmed != nil || confirming)
            } else {
                HStack {
                    Text(title).font(.title3.weight(.semibold))
                    Spacer()
                    Text(PlanOrigin.omniFocus.label).font(.callout).foregroundStyle(Ink.secondary)
                }
                .padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: creationHeader == nil ? Layout.gap : MistLayout.interval) {
                    if let creation = form.reviewCreation {
                        Text(creation.waitingTag == nil ? "新建子任务，保留原项目和父任务。" : "新建同级催办，保留原项目和所在层级。").font(.callout)
                    } else if let mode { Text(mode.guidance).font(.callout) }
                    if let creationSource {
                        field(UI.task) {
                            TextField(UI.task, text: $form.values.title).textFieldStyle(.roundedBorder)
                        }
                        creationSource
                    } else {
                        TextField(UI.task, text: $form.values.title)
                            .textFieldStyle(.plain).font(.title3.weight(.medium))
                            .frame(height: UI.titleHeight).disabled(mode == .move)
                    }
                    PlanScheduleSuggestion(title: form.values.title) { match in
                        do { try form.applySchedule(match); problem = nil }
                        catch { problem = error.localizedDescription }
                    }
                    .disabled(mode == .move)
                    Divider()
                    field(UI.project) {
                        OmniFacetPicker(options: form.projects, selected: project, kind: .project,
                                        limit: TaskFacetSelection.projectLimit, requireProject: form.requiresProject,
                                        projectLabels: form.projectLabels)
                    }.disabled(form.hasChildren || mode == .edit || form.reviewCreation != nil)
                    field(UI.parent) { parentPicker }.disabled(form.hasChildren || form.needsProjectSelection || mode == .edit || mode == .create)
                    if mode != .move {
                        field(UI.tags) {
                            OmniFacetPicker(options: form.tags, selected: Binding(
                                get: { form.values.tagIDs },
                                set: { form.values.tagIDs = form.selectingTag($0, replacing: form.values.tagIDs) }
                            ), kind: .tag, limit: PlanPolicy.maxTags)
                        }
                        Divider()
                        date(.planned, $form.values.planned, original: form.before?.planned,
                             fallback: Layout.calendar.dateInterval(of: .minute, for: .now)?.start ?? .now)
                        date(.due, $form.values.due, original: form.before?.due, fallback: TaskPanelLayout.defaultDue)
                        field("预计时长") {
                            Toggle("设置预计时长", isOn: Binding(
                                get: { form.values.estimatedMinutes != nil },
                                set: { form.values.estimatedMinutes = $0
                                    ? (form.before?.estimatedMinutes ?? PlanCapacitySettings.defaultBlock) : nil }
                            )).labelsHidden().toggleStyle(.switch)
                            if let minutes = form.values.estimatedMinutes {
                                Stepper(value: Binding(get: { minutes }, set: { form.values.estimatedMinutes = $0 }),
                                        in: PlanCapacitySettings.estimatedRange) {
                                    Text(PlanTimeModel.formatMinutes(minutes)).monospacedDigit()
                                }
                                Menu("常用时长") {
                                    ForEach(PlanCapacitySettings.blockChoices, id: \.self) { value in
                                        Button(PlanTimeModel.formatMinutes(value)) { form.values.estimatedMinutes = value }
                                    }
                                }.fixedSize()
                            } else { Text("未估时").foregroundStyle(Ink.secondary) }
                        }
                        if !sequential, let id = form.id, !form.isHistorical,
                           let current = model.plans.items.first(where: { $0.remoteID == id && !$0.missing }) {
                            AwaitButton(model: model, item: current) { finish(.saved($0)) }
                                .disabled(form.changed || form.version != model.plans.generation)
                            OmniActionControl(model: model, item: current) { finish(.saved($0)) }
                                .disabled(form.changed || form.version != model.plans.generation)
                        }
                        field("标星") {
                            Toggle("标记此任务", isOn: Binding(
                                get: { form.values.flagged ?? false }, set: { form.values.flagged = $0 }
                            ))
                        }
                        field(UI.recurrence) {
                            OmniRepeatPicker(values: $form.values, editable: form.canEditRecurrence,
                                             repeating: form.isRepeating, historical: form.isHistorical,
                                             inherited: form.inheritsRecurrence, repeatingChild: form.hasRepeatingDescendant,
                                             changed: form.recurrenceChanged)
                        }
                        .disabled(sequential)
                        field(UI.status) {
                            // A user can check Done before picking the parent. Keep
                            // the control available to clear that conflicting value.
                            let canClear = form.id == nil && form.inheritsRecurrence && form.values.completed
                            Toggle(UI.done, isOn: $form.values.completed).disabled(statusNotice != nil && !canClear)
                            if let statusNotice { notice(statusNotice) }
                        }.disabled(mode != nil)
                    }
                    if form.localDayDiffers { notice(UI.local) }
                }.padding(Layout.margin)
            }
            .disabled(statusOnly || form.isHistorical || saving || unconfirmed != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
            Divider()
            footer
        }
        .frame(width: Desktop.sheetWidth, height: Layout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled()
        .alert(UI.confirmation, isPresented: $confirming) {
            Button(Layout.cancel, role: .cancel) {}
            Button(UI.submit) { save() }.disabled(!canSend)
        } message: {
            Text(verbatim: confirmation)
        }
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if saving { ProgressView().controlSize(.small) }
            let notice = sync.requiresRefresh ? OmniWritePolicy.pending.message :
                (form.needsProjectSelection ? OmniWritePolicy.missingProject.message : nil)
            let status = unconfirmed ?? problem ?? notice ?? (saving ? UI.saving : UI.hint)
            Text(status).font(.callout).lineLimit(UI.lines).help(status)
                .foregroundStyle(unconfirmed == nil && problem == nil ? Ink.secondary : .red)
            Spacer(minLength: .zero)
            if let unconfirmed {
                Button(UI.close) { finish(.needsRefresh(unconfirmed)) }.keyboardShortcut(.cancelAction)
            } else {
                Button(Layout.cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                if !sequential, form.id == nil, insertion != nil {
                    Menu(PlanOutlineUI.sync) {
                        Button(PlanInsertion.child.saveTitle) { prepare(then: .child) }
                            .disabled(form.values.completed)
                        Button(PlanInsertion.sibling.saveTitle) { prepare(then: .sibling) }
                    }.menuStyle(.borderlessButton).fixedSize().disabled(!canSend)
                }
                Button(UI.submit) { prepare(then: nil) }.mistPrimaryAction().disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }.padding(.horizontal, Layout.margin).frame(height: TaskPanelLayout.footerHeight)
    }

    private func prepare(then kind: PlanInsertion?) {
        do {
            try PlanPolicy.checkInput(form.values.title, UI.task, limit: PlanPolicy.maxTitle)
            form.values.title = form.values.title.clean
            _ = try form.change()
            nextInsertion = kind
            problem = nil
            confirming = true
        } catch { problem = error.localizedDescription }
    }

    private var parentPicker: some View {
        Button { choosing = true } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.parentIcon).foregroundStyle(Ink.secondary)
                Text(verbatim: form.parentTitle ?? UI.root).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(form.parentTitle == nil ? Ink.secondary : Ink.primary)
                Spacer(minLength: MistLayout.gap)
                Image(systemName: UI.chevron).font(.caption).foregroundStyle(Ink.secondary)
            }
            .padding(.horizontal, MistLayout.interval).frame(minHeight: TaskPanelLayout.rowHeight)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(form.parentTitle ?? UI.select).accessibilityLabel(UI.select)
        .popover(isPresented: $choosing) {
            OmniParentPicker(draft: form) { parent in
                form.values.parentID = parent
                choosing = false
            }
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: MistLayout.interval) {
            Text(title).frame(width: Layout.fieldWidth, alignment: .leading).foregroundStyle(Ink.secondary)
            content()
        }.frame(maxWidth: .infinity, minHeight: TaskPanelLayout.rowHeight, alignment: .leading)
    }

    private func date(_ anchor: OmniRepeatRule.Anchor, _ value: Binding<Date?>, original: Date?, fallback: Date) -> some View {
        let title = anchor.label
        let required = form.values.recurrence?.anchor == anchor
        return field(title) {
            Toggle(title, isOn: Binding(get: { value.wrappedValue != nil }, set: {
                value.wrappedValue = $0 ? (original ?? fallback) : nil
            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                .disabled(required && value.wrappedValue != nil)
            if value.wrappedValue != nil {
                DatePicker(title, selection: Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 }),
                           in: PlanPolicy.earliest...PlanPolicy.latest, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().fixedSize()
                if required { Text(UI.anchor).font(.caption).foregroundStyle(Ink.accent) }
            } else if anchor == .planned, let schedule = form.inheritedSchedule {
                Text(verbatim: schedule.label).foregroundStyle(Ink.secondary).help(UI.inheritedPlan)
            } else { Text(UI.none).foregroundStyle(Ink.secondary) }
        }
    }

    private func save() {
        guard canSend else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try creationCheck?(form.values)
                let result = try await model.omniWrites.apply(form, store: model.plans, sync: sync,
                    preferences: { model.extensions }, writer: writer, reader: reader) {
                    model.taskLinks.reload()
                    if let issue = model.taskLinks.issue { throw Problem(issue) }
                    return model.taskLinks.items
                }
                switch result {
                case .saved(let item):
                    finish(result)
                    // Continue only after verified readback, never on an
                    // ambiguous response or an unconfirmed external write.
                    if let nextInsertion, let current = model.plans.items.first(where: { $0.id == item.id }) {
                        insertion?.submit(current, nextInsertion)
                    }
                case .needsRefresh(let message): unconfirmed = message
                }
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct OmniParentPicker: View {
    private typealias UI = OmniEditorUI
    let draft: OmniEditDraft
    let choose: (String?) -> Void
    @UIState private var query = ""
    @UIState private var rows = [PlanItem]()
    @UIState private var repeated = Set<String>()
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            TextField(UI.query, text: $query).textFieldStyle(.roundedBorder)
            Button(UI.root) { choose(nil) }.disabled(draft.values.parentID == nil)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                    if let issue { Text(issue).foregroundStyle(.red) }
                    else if rows.isEmpty { Text(UI.empty).foregroundStyle(Ink.secondary) }
                    ForEach(rows) { item in
                        if let id = item.remoteID {
                            Button { choose(id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                                        Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                                        if let name = draft.parentContext(for: id) {
                                            Label(name, systemImage: UI.parentIcon).lineLimit(1)
                                                .font(.caption).foregroundStyle(Ink.secondary)
                                        }
                                    }
                                    Spacer(minLength: MistLayout.gap)
                                    if repeated.contains(item.title) {
                                        Text(verbatim: id).font(.caption.monospaced()).foregroundStyle(Ink.secondary)
                                    }
                                    if draft.values.parentID == id {
                                        Image(systemName: UI.check).foregroundStyle(Ink.accent)
                                    }
                                }
                                .frame(minHeight: PlannerLayout.stripHeight).contentShape(Rectangle())
                            }.help(item.title).buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(PlannerLayout.gap).frame(width: UI.popover.width, height: UI.popover.height)
        .background(Ink.paper).foregroundStyle(Ink.primary)
        .task(id: query) {
            do {
                rows = try draft.parentOptions(query: query)
                var seen = Set<String>()
                repeated = Set(rows.compactMap { seen.insert($0.title).inserted ? nil : $0.title })
                issue = nil
            }
            catch { issue = error.localizedDescription; rows = [] }
        }
    }
}
