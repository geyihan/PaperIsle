import SwiftUI
import IsleCore
import OSLog

enum PlanCreationUI {
    static let showOriginsKey = "PaperIsle.plan.showOrigins"
    static let showOrigins = "显示任务来源"
    static let highlightDuration = Duration.seconds(3)
    static let lines = 2
    static let add = "新建", title = "新建任务", destination = "保存位置"
    static let selectProject = "请选择项目", chooseWithin = "从当前文件夹及其子文件夹中选择项目"
    static let localSave = "保存到本机"
    static let localHint = "仅保存在纸屿，本机备注不会发送到 OmniFocus。"
    static let localOnly = "已保存到纸屿本地。当前视图仅显示 OmniFocus 任务。"
    static let outside = "任务已保存，未匹配当前筛选或日期范围。"
    static let saved = "已保存到本机计划。"
    static let synced = "已写入 OmniFocus 并核对最新任务。"
    static let unlocated = "任务已保存，暂时无法定位。"
    static let partial = "OmniFocus 任务已创建，部分文档关联未保存。请在任务详情中关联，勿重复创建。"
    static let source = "关联文档", attach = "选择文档…", remove = "移除", localLink = "关联仅保存在本机"
    static let shared = "切换时保留标题、计划日、截止时间和关联文档。项目、标签与状态分别设置。"
    static let loading = "正在读取项目和标签…"
    static let unavailable = "暂时无法新建任务"
    static let close = "关闭"
}

struct PlanLocalCreation {
    let form: PlanForm
    let header: (PlanForm) -> AnyView
    let source: AnyView
    let prepare: (PlanItem) throws -> PlanItem
    var fixedGoal = false
}

struct PlanCreationView: View {
    private typealias UI = PlanCreationUI
    private typealias Layout = PlannerLayout

    @ObservedObject var model: Workspace
    let request: PlanCreationRequest
    var fixedGoal = false
    let finish: (PlanItem?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: PlanCreationDraft?
    @UIState private var document: Entry?
    // Shared by both destination forms. Never copied to OmniTaskValues.
    @UIState private var materialDraft = PlanItem(title: "")
    @UIState private var picked = [EntryKey: CustomerWorkbenchDocuments.Revision]()
    @UIState private var picker: TaskDocumentSnapshot?
    @UIState private var failure: String?
    @UIState private var switchError: String?

    var body: some View {
        Group {
            if let draft {
                if draft.useOmni {
                    if let omni = draft.omni {
                        OmniTaskEditor(model: model, draft: omni, creationHeader: { current in
                            AnyView(header(draft, remote: current))
                        }, creationSource: AnyView(source), creationCheck: checkExternal, finish: complete)
                    } else {
                        pending(draft.unavailable ?? UI.unavailable, draft: draft)
                    }
                } else {
                    let creation = PlanLocalCreation(form: draft.local, header: { current in
                        AnyView(header(draft, local: current))
                    }, source: AnyView(source), prepare: prepareLocal, fixedGoal: fixedGoal)
                    PlanEditor(model: model, item: draft.local.item, original: nil, creation: creation) {
                        finish($0, nil)
                    }
                }
            } else {
                pending(failure)
            }
        }
        .task(id: request.id) { await load() }
        .alert(UI.unavailable, isPresented: Binding(get: { switchError != nil }, set: { if !$0 { switchError = nil } })) {
            Button(UI.close) { switchError = nil }
        } message: { Text(switchError ?? UI.unavailable) }
    }

    private func pending(_ message: String?, draft: PlanCreationDraft? = nil) -> some View {
        VStack(spacing: .zero) {
            if let draft { header(draft); Divider() }
            Spacer()
            if let message {
                Text(message).foregroundStyle(Ink.secondary).padding(Layout.margin)
            } else { ProgressView(UI.loading).controlSize(.small) }
            Spacer()
            Divider()
            HStack {
                Spacer()
                Button(Layout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
        }
        .frame(width: Desktop.sheetWidth, height: Layout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func header(_ state: PlanCreationDraft, local: PlanForm? = nil, remote: OmniEditDraft? = nil) -> some View {
        HStack {
            Label(request.insertion?.kind.title ?? UI.title, systemImage: PlanPolicy.symbol)
                .font(.title3.weight(.semibold))
            Spacer()
            if request.insertion != nil {
                Text(PlanOrigin.local.label).font(.callout).foregroundStyle(Ink.secondary)
            } else {
                destination(state, local: local, remote: remote)
            }
        }.padding(.horizontal, Layout.margin).frame(height: Layout.topHeight)
    }

    @ViewBuilder private func destination(_ state: PlanCreationDraft, local: PlanForm?, remote: OmniEditDraft?) -> some View {
            Text(UI.destination).font(.callout).foregroundStyle(Ink.secondary)
            Picker(UI.destination, selection: Binding(get: { state.useOmni }, set: { external in
                guard external != state.useOmni else { return }
                var changed = state
                if external {
                    guard let local else { return }
                    if let reason = state.unavailable { switchError = reason; return }
                    do { try changed.switchToOmni(local) }
                    catch { switchError = error.localizedDescription; return }
                } else {
                    changed.switchToLocal(remote)
                }
                draft = changed
            })) {
                Text(PlanOrigin.local.label).tag(false)
                Text(PlanOrigin.omniFocus.label).tag(true).disabled(state.omni == nil)
            }
            .navigationSegments().frame(width: Layout.pickerWidth)
            .help(state.unavailable ?? UI.shared)
    }

    @ViewBuilder private var source: some View {
        HStack(spacing: MistLayout.interval) {
            Text(UI.source).frame(width: Layout.fieldWidth, alignment: .leading).foregroundStyle(Ink.secondary)
            if let document {
                let label = document.libraryName + PlanPolicy.separator + document.doc.title
                Text(verbatim: label).lineLimit(UI.lines).truncationMode(.middle).help(label)
                Spacer(minLength: .zero)
                Button(UI.remove) { self.document = nil }
            } else {
                Button(UI.attach) {
                    picker = TaskDocumentSnapshot(version: request.version, shelves: model.shelves,
                                                  state: model.local, indexes: model.indexes)
                }
                .disabled(model.inProgress)
                .popover(item: $picker) { snapshot in
                    TaskDocumentPicker(snapshot: snapshot, close: { picker = nil }) { target in
                        guard snapshot.version == model.plans.generation else { throw PlanArchivePolicy.stale }
                        document = try snapshot.resolve(target, in: model.shelves)
                        picker = nil
                    }
                }
            }
            Text(UI.localLink).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
        }.frame(maxWidth: .infinity, alignment: .leading)
        TaskMaterialsView(model: model, item: $materialDraft, picked: $picked, canReveal: false, canEdit: true)
            .onChange(of: document?.id, initial: true) { _, key in
                materialDraft.key = key
                if let key, let links = materialDraft.materials, links.contains(where: { $0.key == key }) {
                    let rest = links.filter { $0.key != key }
                    materialDraft.materials = rest.isEmpty ? nil : rest
                    picked[key] = nil
                }
            }
    }

    private var anchor: Clipping? {
        document?.id == request.seed?.key ? request.seed?.anchor : nil
    }

    private func preflight() throws {
        try model.plans.checkRevision(request.version)
        try materialDraft.validateMaterials()
        try model.validateMaterialChoices(materialDraft, picked: picked)
        if let document {
            guard model.isTaskSourceCurrent(document), anchor == nil || anchor?.modified == document.doc.modified
            else { throw ExistingTaskLink.staleDocument }
        }
    }

    private func prepareLocal(_ item: PlanItem) throws -> PlanItem {
        try preflight()
        let work = try model.plans.preferences.workScope.resolve(catalog: model.omniEnabled ? model.plans.catalog : nil)
        guard work.includes(item) else { throw PlanWorkScope.outside }
        var next = item
        next.key = document?.id
        next.libraryName = document?.libraryName
        next.anchor = anchor
        next.materials = materialDraft.materials
        try next.validate()
        return next
    }

    private func checkExternal(_ values: OmniTaskValues) throws {
        guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
        try preflight()
        if let document {
            try model.taskLinks.checkRevision()
            try model.taskLinks.checkCapacity(for: document.id, title: ExistingTaskLink.fallbackTitle(values.title.clean))
        }
    }

    private func complete(_ outcome: OmniWriteback.Outcome) {
        switch outcome {
        case .needsRefresh(let message): finish(nil, message)
        case .saved(let item):
            var linked = item
            do {
                if let document {
                    linked = try model.attachExistingTask(item, to: document, anchor: anchor, version: model.plans.generation)
                }
                if let extras = materialDraft.materials {
                    try model.validateMaterialChoices(materialDraft, picked: picked)
                    var next = linked
                    try next.appendMaterials(extras)
                    try model.plans.save(next, replacing: linked)
                    linked = next
                }
                finish(linked, nil)
            } catch {
                PlanWorkflow.log.error("Created task verified but local document association failed")
                finish(linked, UI.partial)
            }
        }
    }

    @MainActor private func load() async {
        guard draft == nil else { return }
        let store = model.plans
        let items = store.items, preferences = store.preferences, catalog = store.catalog
        let pending = model.omniRefresh.requiresRefresh, enabled = model.omniEnabled
        let input = request
        let worker = Task.detached(priority: .userInitiated) {
            try input.resolve(items: items, preferences: preferences, catalog: catalog, enabled: enabled, pending: pending)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard input.version == store.generation else { throw PlanArchivePolicy.stale }
            if let key = input.seed?.key {
                guard let shelf = model.shelves.first(where: { $0.id == key.library }),
                      let doc = shelf.library.documents.first(where: { $0.id == key.document }) else {
                    throw ExistingTaskLink.staleDocument
                }
                document = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
            }
            materialDraft = result.local.item
            draft = result
        } catch is CancellationError {} catch {
            PlanWorkflow.log.error("Could not prepare creation context")
            failure = error.localizedDescription
        }
    }
}
