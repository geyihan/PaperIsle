import SwiftUI
import IsleCore
import OSLog

/// This queue only prepares a preview. The ordinary SOP session remains the
/// sole owner of confirmation, write leases, receipts and restart recovery.
@MainActor
final class SOPBatchSession: ObservableObject {
    enum Status: String {
        case available = "可预览"
        case bound = "已有步骤关联"
        case resume = "核对已有进度"
        case occupied = "需先结束其他进度"
        case missing = "请先保存实施方案"
        case changed = "来源或关联已变化"

        var accessible: Bool {
            switch self {
            case .available, .bound, .resume: true
            case .occupied, .missing, .changed: false
            }
        }
    }

    struct Row: Identifiable {
        let id: String
        let label: String
        let title: String
        let status: Status
    }
    struct Route: Identifiable {
        let id = UUID()
        let project: String
        let preview: SOPPreview
    }

    let model: Workspace
    let customer: OmniCustomerScope?
    private let batch: ProjectTemplateBatch
    private let mount: Mount?
    private let permit: OmniAutomation.Permit
    private let access: SOPAccess
    private let journal: SOPJournal
    private var job: Task<Void, Never>?
    @Published private(set) var rows = [Row]()
    @Published private(set) var busy = false
    @Published private(set) var revoked = false
    @Published private(set) var issue: String?
    @Published var route: Route?

    init(model: Workspace, customer: OmniCustomerScope?, batch: ProjectTemplateBatch, library: UUID,
         expectedMount: Mount? = nil) {
        self.model = model
        self.customer = customer
        self.batch = batch
        if let expectedMount {
            mount = expectedMount.id == library ? expectedMount : nil
        } else {
            mount = model.writable.first { $0.id == library }?.mount
        }
        permit = model.omniRefresh.permit
        access = SOPAccess(model, customer: customer)
        journal = SOPJournal(home: model.files.home)
    }

    func cancel() { job?.cancel() }

    func invalidate() {
        cancel()
        route = nil
        rows = []
        revoked = true
        issue = SOPSession.Message.revoked
    }

    func monitor() async {
        do { try await access.monitor() }
        catch { if !Task.isCancelled { invalidate() } }
    }

    private func destination() throws -> Mount {
        try Task.checkCancellation()
        try SOPPreview.checkAccess(model, permit: permit)
        try access.check()
        guard !revoked, let mount, model.markdownNotices[mount.id] == nil,
              model.writable.contains(where: {
                  $0.mount == mount && $0.mount.path.utf8.elementsEqual(mount.path.utf8)
              }) else { throw ProjectTemplateBatch.Rule.invalid }
        return mount
    }

    private func status(_ project: String, output: ProjectTemplate.Output, key: EntryKey,
                        snapshot: SOPJournal.Snapshot) -> Status {
        if let run = snapshot.run, run.project != project || run.key != key { return .occupied }
        guard let entry = model.materialEntry(key) else { return .missing }
        guard ProjectTemplateNote.matches(entry.doc, id: output.id, title: output.title, body: output.body),
              entry.library.pendingIdentities[key.document] == nil,
              !entry.library.missingReferences.contains(key.document),
              !ProjectTemplateNote.conflicts(key, project: project, items: model.plans.items),
              !model.plans.projectDocuments.contains(where: { $0.key != project && $0.value.contains(key) })
        else { return .changed }
        if snapshot.run != nil { return .resume }
        if let binding = snapshot.binding(key, project) {
            return binding.folders == batch.folders ? .bound : .changed
        }
        return .available
    }

    private func list() async throws -> [Row] {
        let mount = try destination()
        let store = model.plans, version = store.generation
        let items = store.items, catalog = store.catalog, work = store.preferences.workScope
        let (directory, snapshot) = try await MaterialReviewPage.background { [customer, journal] in
            let directory = try SOPProjects(items: items, catalog: catalog, work: work,
                                            customer: customer, inspecting: true)
            return (directory, try journal.read())
        }
        _ = try destination()
        try store.checkRevision(version)
        try batch.check(directory, zone: .current)
        return try batch.entries.map { entry in
            guard let output = entry.template.documents.first, let label = directory.labels[entry.id] else {
                throw ProjectTemplateBatch.Rule.invalid
            }
            let key = EntryKey(library: mount.id, document: output.id)
            return Row(id: entry.id, label: label, title: output.title,
                       status: status(entry.id, output: output, key: key, snapshot: snapshot))
        }
    }

    /// Never reuse the list's earlier eligibility decision. Verify the exact
    /// saved instance, current project path and any competing run again.
    func prepare(_ project: String) async throws -> Route {
        let mount = try destination()
        guard SOPRun.validID(project), let entry = batch.entries.first(where: { $0.id == project }),
              let output = entry.template.documents.first else { throw ProjectTemplateBatch.Rule.invalid }
        let key = EntryKey(library: mount.id, document: output.id)
        let snapshot = try await MaterialReviewPage.background { [journal] in try journal.read() }
        _ = try destination()
        guard status(project, output: output, key: key, snapshot: snapshot).accessible,
              let source = model.materialEntry(key) else { throw SOPJournal.Policy.stale }
        let preview = try await SOPPreview.prepare(source, in: model, customer: customer)
        try await MaterialReviewPage.background { [journal] in try journal.checkCurrent(snapshot) }
        _ = try destination()
        try preview.check(model)
        try batch.check(preview.projects, zone: .current)
        guard preview.source.key == key, preview.source.mount == mount,
              status(project, output: output, key: key, snapshot: snapshot).accessible else {
            throw SOPJournal.Policy.stale
        }
        if let run = snapshot.run { _ = try run.nodes(in: preview) }
        return Route(project: project, preview: preview)
    }

    @discardableResult
    func load(project: String? = nil) -> Task<Void, Never>? {
        guard !busy, !revoked, route == nil else { return nil }
        if let project, !rows.contains(where: { $0.id == project && $0.status.accessible }) { return nil }
        busy = true
        issue = nil
        let task = Task { @MainActor in
            defer { busy = false; job = nil }
            do {
                if let project { route = try await prepare(project) }
                else { rows = try await list() }
            } catch {
                guard !Task.isCancelled else { return }
                rows = []
                issue = model.omniRefresh.requiresRefresh ? SOPSession.Message.unresolved :
                    SOPBatchSheet.UI.failed
                PlanArchivePolicy.log.warning("SOP batch preview unavailable, no step dispatched")
            }
        }
        job = task
        return task
    }
}

struct SOPBatchSheet: View {
    enum UI {
        static let title = "按项目创建任务树…", heading = "批次任务树"
        static let hint = "选择已保存实施方案的项目，核对每个步骤后再确认创建。结束当前记录后可切换项目。"
        static let recovery = "关闭后可从 SOP 大纲入口继续核对。结果不明时请先手动同步，勿重复创建。"
        static let failed = "无法核对本批次。请检查已保存的实施方案、项目范围和本机 SOP 进度。"
        static let open = "核对任务树", refresh = "重新核对", close = "关闭"
        static let rows = "本批次已有项目", icon = "list.bullet.indent"
        static let width: CGFloat = 604, compact: CGFloat = 470, height: CGFloat = 412
        static let lines = 1
    }

    @StateObject private var session: SOPBatchSession
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @Environment(\.dismiss) private var dismiss
    @UIState private var selected: String?

    init(model: Workspace, customer: OmniCustomerScope?, batch: ProjectTemplateBatch, library: UUID,
         expectedMount: Mount? = nil) {
        self.model = model
        store = model.plans
        _session = StateObject(wrappedValue: SOPBatchSession(model: model, customer: customer,
                                                            batch: batch, library: library, expectedMount: expectedMount))
    }

    private var eligible: Bool {
        session.rows.contains { $0.id == selected && $0.status.accessible }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Label(UI.heading, systemImage: UI.icon).font(.title3.bold())
                Spacer()
                if session.busy { ProgressView().controlSize(.small) }
                Button(UI.refresh) { session.load() }.disabled(session.busy || session.revoked)
            }
            Text(UI.hint).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let issue = session.issue { Text(verbatim: issue).foregroundStyle(.red) }
            List(session.rows, selection: $selected) { row in
                HStack {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: row.label).font(.headline).lineLimit(UI.lines)
                        Text(verbatim: row.title).font(.callout).foregroundStyle(.secondary).lineLimit(UI.lines)
                    }
                    Spacer()
                    Text(row.status.rawValue).fixedSize()
                }
                .help(Text(verbatim: row.label))
                .accessibilityElement(children: .combine)
            }
            .accessibilityLabel(UI.rows).disabled(session.busy)
            Text(UI.recovery).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(UI.close) { session.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(UI.open) {
                    if let selected { session.load(project: selected) }
                }.keyboardShortcut(.defaultAction).disabled(!eligible || session.busy)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: UI.compact, idealWidth: UI.width, maxWidth: UI.width)
        .frame(height: UI.height)
        .task { session.load(); await session.monitor() }
        .onChange(of: model.companionEnabled) { if !model.companionEnabled { session.invalidate() } }
        .onChange(of: store.generation) { session.load() }
        .onDisappear { session.cancel() }
        .sheet(item: $session.route, onDismiss: { session.load() }) { route in
            SOPPreviewSheet(model: model, customer: session.customer, preview: route.preview,
                            lockedProject: route.project)
        }
    }
}
