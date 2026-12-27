import SwiftUI
import IsleCore
import OSLog

extension OmniAction {
    enum Result { case note(String), saved(PlanItem) }

    @MainActor static func run(_ kind: Kind, date: Date?, item: PlanItem, version: UUID, store: PlanStore,
                              sync: OmniRefreshController, preferences: () -> ExtensionPreferences,
                              execution: ExecutionRoute? = nil, reader: OmniPlanReader = .init(), transport: @escaping OmniTaskWriter.Transport = {
        try OmniFocusScript.run($0, source: OmniTaskWriteScript.program(expression), outputLimit: Limits.responseBytes)
    }, links: () throws -> [TaskLink]) async throws -> Result {
        let access = preferences()
        let permit = sync.permit
        guard OmniPlanSync.Trigger.manual.permitted(access) else { throw ExtensionPreferences.unavailable }
        try store.checkRevision(version)
        try Task.checkCancellation()
        let intent = try Self(item: item, store: store, kind: kind, date: date, execution: execution)
        if kind == .view {
            let result = try await permit.scoped { try await intent.send(transport: transport) }
            guard permit.current, let body = result else { throw Self.unsupported }
            try Task.checkCancellation()
            guard access.sameOmniSettings(as: preferences()) else { throw ExtensionPreferences.unavailable }
            try store.checkRevision(version)
            try permit.checkSettings()
            return .note(body)
        }
        try sync.beginWrite(.editor, operation: .action, items: [item], store: store)
        defer { sync.endWrite() }
        OmniWritePolicy.log.info("External action confirmed, operation \(kind.rawValue, privacy: .public)")
        do {
            _ = try await permit.scoped { try await intent.send(transport: transport) }
        } catch let rejection as TaskNotCreated {
            throw rejection
        } catch {
            sync.wroteTask(.needsRefresh(Self.uncertain))
            throw Problem(Self.uncertain)
        }
        // Once a receipt exists, even a definite failure of a subsequent
        // operation cannot undo the external write.
        do {
            guard permit.current, access.sameOmniSettings(as: preferences()) else { throw Self.stale }
            try store.checkRevision(version)
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                                           verifyingWrite: true, permit: permit, validateReadback: intent.validateReadback,
                                           links: links)
            let current = try intent.verify(in: store)
            sync.wroteVerified()
            OmniWritePolicy.log.info("External action verified")
            return .saved(current)
        } catch {
            sync.wroteTask(.needsRefresh(Self.uncertain))
            throw Problem(Self.uncertain)
        }
    }
}

extension Workspace {
    func verifiedOmniLinks() throws -> [TaskLink] {
        taskLinks.reload()
        if let issue = taskLinks.issue { throw Problem(issue) }
        return taskLinks.items
    }
}

struct OmniActionControl: View {
    let model: Workspace
    let item: PlanItem
    var linkOnly = false
    let saved: (PlanItem) -> Void
    @UIState private var open = false

    var body: some View {
        Button(linkOnly ? "追加纸屿回链…" : "备注与更多操作…") { open = true }
            .disabled(!model.omniEnabled || item.missing)
            .sheet(isPresented: $open) {
                OmniActionPanel(model: model, item: item, linkOnly: linkOnly) { result in
                    open = false
                    saved(result)
                }
            }
    }
}

private struct OmniActionPanel: View {
    typealias Kind = OmniAction.Kind
    @ObservedObject var model: Workspace
    let item: PlanItem
    let linkOnly: Bool
    let saved: (PlanItem) -> Void
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @UIState private var version: UUID
    @UIState private var approval: OmniAutomation.Permit
    @UIState private var note: String?
    @UIState private var proposed: Date
    @UIState private var pending: Kind?
    @UIState private var busy = false
    @UIState private var problem: String?
    @UIState private var copied = false
    @UIState private var copying: Task<Void, Never>?
    @UIState private var cleared = false
    @UIState private var active = true
    private var meta: OmniCatalog.TaskMeta? { item.remoteID.flatMap { plans.catalog?.taskMeta?[$0] } }
    private var caps: OmniCapabilities { plans.catalog?.capabilities ?? .init() }
    private var current: Bool { approval.current && plans.generation == version && model.omniEnabled && active }

    init(model: Workspace, item: PlanItem, linkOnly: Bool, saved: @escaping (PlanItem) -> Void) {
        self.model = model
        self.item = item
        self.linkOnly = linkOnly
        self.saved = saved
        plans = model.plans
        sync = model.omniRefresh
        _version = State(initialValue: model.plans.generation)
        _approval = State(initialValue: model.omniRefresh.permit)
        let start = item.remoteID.flatMap { model.plans.catalog?.taskMeta?[$0]?.deferDate }
        _proposed = State(initialValue: start ?? PlanPolicy.calendar.dateInterval(of: .minute, for: .now)?.start ?? .now)
    }

    private func label(_ kind: Kind) -> String {
        switch kind {
        case .view: "查看 OmniFocus 备注"
        case .append: "追加纸屿回链"
        case .drop: "放弃任务"
        case .deferred: cleared ? "清除独立延后时间" : "设置延后时间"
        case .sequence: meta?.sequential == true ? "改为并行子任务" : "改为顺序子任务"
        case .autoComplete: meta?.completedByChildren == true ? "关闭子任务全部完成时自动完成" : "子任务全部完成时自动完成"
        }
    }

    private func detail(_ kind: Kind) -> String {
        switch kind {
        case .append: "仅向 OmniFocus 备注末尾追加本机文档链接。链接含库、文档和关联标识，可能随 OmniFocus 同步。"
        case .drop: "此项将在 OmniFocus 中放弃，不计入完成。仅允许普通叶子任务。"
        case .deferred: cleared ? "移除本任务的延后时间，仍可能受上级限制。" : proposed.formatted()
        case .sequence: "将影响整组子任务的可用顺序。"
        case .autoComplete: "将改变此任务组在最后一个子任务完成时的行为。"
        case .view: ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(verbatim: item.title).font(.headline).lineLimit(2)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    if !current { Text("任务或授权已变化，请关闭并重新打开。") }
                    else {
                        if !linkOnly {
                            Button(OmniShortcut.action) { copyShortcut() }.disabled(!canCopy)
                            Text(copied ? OmniShortcut.copied : OmniShortcut.hint)
                                .font(.callout).foregroundStyle(Ink.secondary)
                            Divider()
                            Button(label(.view)) { run(.view) }.disabled(!caps.supports(.notes))
                            if let note {
                                Text(verbatim: note.isEmpty ? "没有备注" : note)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if item.key != nil {
                            Text(detail(.append)).font(.callout).foregroundStyle(Ink.secondary)
                            Button(label(.append)) { pending = .append }.disabled(!caps.canAppend)
                        }
                        if !linkOnly { controls }
                        if sync.requiresRefresh { Text(OmniWritePolicy.pending.message) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.disabled(busy || copying != nil || sync.requiresRefresh)
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy || copying != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
        }
        .padding(PlannerLayout.margin).frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .interactiveDismissDisabled(busy)
        .onDisappear { active = false; note = nil; copying?.cancel() }
        .onChange(of: current) { _, ok in if !ok { note = nil; pending = nil; copying?.cancel() } }
        .confirmationDialog("确认写入 OmniFocus？", isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { kind in
                Button(label(kind), role: kind == .drop ? .destructive : nil) { run(kind) }
                Button("取消", role: .cancel) {}
            } message: { kind in Text(detail(kind)) }
    }

    @ViewBuilder private var controls: some View {
        Divider()
        if let meta, caps.supports(.deferred) {
            Text(meta.deferDate.map { "当前延后至 " + $0.formatted() } ?? "未单独设置延后时间")
            DatePicker("延后至", selection: $proposed, in: PlanPolicy.earliest...PlanPolicy.latest)
            HStack {
                Button("设置延后时间…") { cleared = false; pending = .deferred }.disabled(proposed == meta.deferDate)
                if meta.deferDate != nil {
                    Button("清除延后时间…") { cleared = true; pending = .deferred }
                }
            }
        }
        if let id = item.remoteID, plans.catalog?.parents.values.contains(id) == true {
            if caps.supports(.sequential), meta != nil {
                Button(label(.sequence)) { pending = .sequence }
            }
            if caps.supports(.autoComplete), meta?.completedByChildren != nil {
                Button(label(.autoComplete)) { pending = .autoComplete }
            }
        } else if caps.supports(.drop) {
            Button(label(.drop), role: .destructive) { pending = .drop }
        }
    }

    private var canCopy: Bool {
        current && !linkOnly && !busy && model.companionEnabled && sync.reading == nil &&
            !sync.requiresRefresh && !model.omniWrites.busy && pending == nil
    }

    private func copyShortcut() {
        guard canCopy, copying == nil else { return }
        copied = false
        problem = nil
        copying = Task { @MainActor in
            defer { copying = nil }
            do {
                try await OmniShortcut.copy(item: item, version: version, store: plans,
                                            authorized: { canCopy }, write: OmniShortcut.writeToClipboard)
                copied = true
            } catch {
                guard current, !Task.isCancelled else { return }
                problem = (error as? Problem)?.message == OmniShortcut.failed ?
                    OmniShortcut.failed : OmniShortcut.unavailable
                PlanArchivePolicy.log.warning("Companion shortcut copy failed")
            }
        }
    }

    private func run(_ kind: Kind) {
        guard current, !busy, copying == nil else { return }
        if kind == .view { note = nil }
        busy = true
        problem = nil
        let date = kind == .deferred && !cleared ? proposed : nil
        Task { @MainActor in
            defer { busy = false }
            do {
                guard current else { throw OmniAction.stale }
                let result = try await OmniAction.run(kind, date: date, item: item, version: version,
                    store: plans, sync: sync, preferences: { model.extensions }, links: model.verifiedOmniLinks)
                switch result {
                case .note(let body): if current { note = body }
                case .saved(let value): note = nil; saved(value)
                }
            } catch { problem = error.localizedDescription }
        }
    }
}
