import SwiftUI
import IsleCore
import OSLog

/// The sheet can outlive the source preview. Keep the original mount grants
/// and permission token through version comparisons and queued file exports.
struct DeliveryAccess: Sendable {
    private let stamp: MaterialReviewStamp
    private let files: WorkspaceFiles
    private let permit: OmniAutomation.Permit

    @MainActor init(_ model: Workspace) {
        stamp = MaterialReviewStamp(model, customer: nil)
        files = model.files
        permit = model.omniRefresh.permit
    }

    func checkAccess() throws {
        try Task.checkCancellation()
        guard stamp.enabled, permit.current else { throw ExtensionPreferences.unavailable }
        try stamp.checkAccess(files)
        guard permit.current else { throw ExtensionPreferences.unavailable }
    }

    @MainActor func check(_ model: Workspace, input: DeliveryInput, history: ReportSourceStamp? = nil) throws {
        guard model.companionEnabled, !model.omniRefresh.requiresRefresh, model.files.home == files.home,
              model.omniRefresh.permit.identity == permit.identity, input.version == stamp.version,
              model.plans.generation == input.version else { throw ReportPolicy.stale }
        if let history, history != input.source {
            try history.check(store: model.plans, shelves: model.shelves)
        }
        try input.source.check(store: model.plans, shelves: model.shelves)
        try checkAccess()
    }

    @MainActor func monitor() async throws {
        try await stamp.monitorAccess(files)
    }
}

struct DeliverySheet: View {
    private typealias UI = DeliveryUI
    @ObservedObject var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    let input: DeliveryInput
    let onNote: (ReportTransfer) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: ReportSession
    @UIState private var access: DeliveryAccess
    @UIState private var page: ProjectDelivery?
    @UIState private var draft = DeliveryDraft()
    @UIState private var output: PlanReport?
    @UIState private var preview = false
    @UIState private var approved = false
    @UIState private var invalid = false
    @UIState private var busy = false
    @UIState private var message: String?
    @UIState private var closeout: CloseoutSession?
    @UIState private var preparing: Task<Void, Never>?
    @UIState private var noteSaved = false

    init(model: Workspace, input: DeliveryInput, book: ReportJournal?, onNote: @escaping (ReportTransfer) -> Void) {
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        self.input = input
        self.onNote = onNote
        _session = StateObject(wrappedValue: ReportSession(home: model.plans.reportHome, book: book))
        _access = UIState(initialValue: DeliveryAccess(model))
        if case .delivery(let saved) = book?.current.content { _draft = UIState(initialValue: saved) }
    }

    private var valid: Bool {
        !invalid && model.omniEnabled && !sync.requiresRefresh && store.generation == input.version &&
            store.issue == nil && input.context.zone == TimeZone.current.identifier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                Button(UI.close) { if session.flush() { dismiss() } }.keyboardShortcut(.cancelAction)
            }
            if !valid {
                Text(UI.stale).foregroundStyle(.secondary)
                ScrollView { Text(verbatim: draft.selection.summary).textSelection(.enabled) }
            } else if let page {
                HStack(alignment: .top, spacing: UI.gap) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: UI.gap) {
                            Text(verbatim: page.name).font(.title3.bold())
                            if !preview {
                                ReportLayoutPicker(home: store.reportHome, audience: draft.audience,
                                                   layout: Binding(get: { draft.selection.layout }, set: { layout in
                                    var next = draft
                                    next.selection.layout = layout
                                    update(next)
                                })).id(draft.audience)
                            }
                            Text(input.context.filter.sources.label + PlanReport.Format.separator +
                                 UI.status + PlanReport.Format.date(input.synced, time: true)).font(.caption)
                            if !preview && draft.audience == .team {
                                DossierButton(model: model, input: input, page: page)
                            }
                            DeliveryMetrics(page: page)
                            Text(UI.boundary).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(width: UI.metricsWidth)
                    Divider()
                    if preview {
                        previewPanel
                    } else {
                        DeliverySelection(page: page, draft: Binding(get: { draft }, set: { next in update(next) }))
                    }
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            if let message { Text(message).font(.caption).lineLimit(2).help(message) }
            Divider()
            ReportSaveBar(session: session, pin: pin, close: { dismiss() }, model: model,
                          valid: valid && page != nil, verify: verifyHistory, restore: restore)
            if valid, page != nil {
                HStack {
                    Button(preview ? UI.back : UI.preview) {
                        do {
                            if !preview { try access.checkAccess() }
                            preview.toggle()
                            approved = false
                        } catch { invalid = true }
                    }
                    Spacer()
                    Group {
                        Button(CloseoutUI.menu) { prepareCloseout() }
                        Button(UI.note) { transfer() }
                        Button(UI.export) { export() }
                        Button(UI.copy) { copy() }.themedPrimary()
                    }.disabled(!preview || !approved || output == nil)
                }
            }
        }
        .padding().frame(width: UI.size.width, height: UI.size.height)
        .interactiveDismissDisabled().disabled(busy)
        .sheet(item: $closeout, onDismiss: {
            if noteSaved { dismiss() }
        }) { note in
            CloseoutSheet(model: model, session: note) { noteSaved = true }
        }
        .onDisappear { preparing?.cancel(); session.flush() }
        .task { await load() }
        .task(id: draft) { if let page { await render(page, draft) } }
        .task {
            do { try await store.monitorRevision(input.version) }
            catch { if !Task.isCancelled { invalid = true } }
        }
        .task {
            do { try await store.taskLinks.monitorRevision() }
            catch { if !Task.isCancelled { invalid = true } }
        }
        .task {
            do { try await access.monitor() }
            catch { if !Task.isCancelled { invalid = true } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in invalid = true }
        .onChange(of: model.shelves.map(CustomerWorkbenchDocuments.Revision.init)) { _, _ in
            do { try check() } catch { invalid = true }
        }
        .onChange(of: valid) { _, valid in
            if !valid {
                approved = false
                preview = false
                output = nil
                page = nil
                invalid = true
                ReportPolicy.log.warning("Retired delivery preview after a source or permission change")
            }
        }
    }

    private var previewPanel: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            Text(draft.audience == .team ? UI.teamHint : UI.hint).font(.callout)
            ScrollView {
                Text(verbatim: output?.markdown ?? UI.noWork).textSelection(.disabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle(input.context.filter.sources == .all ? UI.mixed : UI.confirm, isOn: $approved)
                .toggleStyle(.checkbox).disabled(output == nil)
        }
    }

    private func load() async {
        do {
            let task = Task.detached(priority: .userInitiated) { [input] in try input.load() }
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                onCancel: { task.cancel() })
            try Task.checkCancellation()
            try check()
            page = result
            await render(result, draft)
        } catch { if !Task.isCancelled { invalid = true } }
    }

    private func update(_ next: DeliveryDraft) {
        guard valid, !busy, !preview, next != draft else { return }
        do { try next.validate() }
        catch { message = error.localizedDescription; return }
        draft = next
        approved = false
        message = nil
        output = nil
        stage()
    }

    private func render(_ page: ProjectDelivery, _ value: DeliveryDraft) async {
        guard valid else { return }
        do {
            let date = input.opened
            let task = Task.detached { try page.report(value, asOf: date) }
            let report = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                onCancel: { task.cancel() })
            guard valid, !Task.isCancelled, value == draft else { return }
            output = report
            if session.pending != nil { stage() }
            else { session.completeSnapshot(report.markdown) }
        } catch {
            if !Task.isCancelled && value == draft { message = error.localizedDescription }
        }
    }

    private func stage() {
        session.stage(.init(context: input.context, source: input.source,
                            content: .delivery(draft), snapshot: output?.markdown))
    }

    private func pin() {
        if session.pending == nil && session.book == nil { stage() }
        session.flush(pin: true)
    }

    private func check() throws {
        guard valid else { throw ReportPolicy.stale }
        try access.check(model, input: input)
    }

    private func verifyHistory(_ item: ReportEntry) throws {
        guard valid, item.context == input.context, item.deliveryAudience == draft.audience else { throw ReportPolicy.stale }
        try access.check(model, input: input, history: item.source)
    }

    private func restore(_ item: ReportEntry) throws {
        try verifyHistory(item)
        let restored = try session.restore(item.id)
        guard case .delivery(let saved) = restored.content else { throw ReportPolicy.invalid }
        if draft != saved { output = nil }
        draft = saved
        preview = false
        approved = false
        message = nil
    }

    private func checked() -> PlanReport? {
        guard preview, approved, !busy, let output else { return nil }
        do { try check(); return output }
        catch { invalid = true; return nil }
    }

    private func copy() {
        guard let report = checked() else { return }
        let board = NSPasteboard.general
        board.clearContents()
        message = board.setString(report.markdown, forType: .string) ? UI.copied : UI.failure
    }

    private func prepareCloseout() {
        guard let approved = checked(), session.canExportText, preparing == nil else { return }
        pin()
        guard session.pending == nil, let book = session.book else { return }
        let permit = sync.permit
        let selection = draft
        message = nil
        busy = true
        preparing = Task { @MainActor in
            defer { busy = false; preparing = nil }
            do {
                let note = try await CloseoutSession.prepare(input: input, draft: selection, approved: approved,
                                                              book: book, permit: permit, model: model)
                try Task.checkCancellation()
                try check()
                guard self.approved, preview, selection == draft, session.book?.revision == book.revision
                else { throw CloseoutUI.unavailable }
                closeout = note
            } catch {
                message = (error as? Problem)?.message == CloseoutUI.exists.message
                    ? CloseoutUI.exists.message : CloseoutUI.unavailable.message
            }
        }
    }

    private func transfer() {
        guard let report = checked() else { return }
        guard model.canSwitchEditor, model.writable.contains(where: { $0.mode == .local }) else {
            message = PlannerLayout.noteUnavailable
            return
        }
        pin()
        guard session.pending == nil else { return }
        do {
            try check()
            onNote(ReportTransfer(document: try report.draft(), source: input.source, requiresOmni: true))
        } catch { message = error.localizedDescription }
    }

    private func export() {
        guard let before = checked(),
              let file = MarkdownExport.destination(named: MarkdownExport.filename(before.filename)),
              let report = checked(), report.markdown == before.markdown else { return }
        pin()
        guard session.canExportText else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard preview, approved, output?.markdown == report.markdown else { throw ReportPolicy.stale }
                try check()
                let excluded = model.shelves.map(\.library.root) + [Desktop.home]
                try await Task.detached(priority: .userInitiated) { [access] in
                    try access.checkAccess()
                    try MarkdownExport.report.write(report.markdown, to: file, excluding: excluded)
                }.value
                message = UI.saved
            } catch { message = UI.failure }
        }
    }
}
