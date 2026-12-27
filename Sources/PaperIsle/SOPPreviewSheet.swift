import SwiftUI
import IsleCore
import OSLog

struct SOPPreviewSheet: View {
    enum UI {
        static let title = "从 SOP 大纲创建任务树…"
        static let heading = "SOP 项目树预览"
        static let batchReturn = "关闭此窗口后，可返回批次核对下一项目。"
        static let select = "选择文档…"
        static let hint = "选择已保存的 Markdown 正文。只预览标题和列表，跳过已勾选的分支。"
        static let privacy = "勾选步骤及上级。旧版已导入的任务请先核对变更，再逐行粘贴任务链接认领，避免重复创建。"
        static let project = "目标项目"
        static let changes = "核对变更"
        static let steps = "选择步骤"
        static let additions = "选择新增及上级"
        static let bind = "认领已有任务…"
        static let confirmBinding = "仅在本机将该原文行与链接中的任务建立关联？"
        static let bindHint = "旧版导入可选中单行，逐级粘贴已有任务链接。原文、项目、上级及任务标题必须一致。"
        static let noActive = "没有待创建步骤。可核对已完成行和历史关联。"
        static let close = "关闭"
        static let stale = "计划、来源或授权已变化，请重新选择文档。"
        static let width: CGFloat = 618
        static let height: CGFloat = 506
        static let indent: CGFloat = 14
        static let labelLines = 2
        static let icon = "list.bullet.indent"
        static func count(_ selected: Int, _ total: Int, _ skipped: Int) -> String {
            "已选 \(selected) / \(total) 项，跳过 \(skipped) 个已完成分支内的步骤"
        }
        static func level(_ node: SOPOutline.Node) -> String {
            "第 \(node.line) 行，第 \(node.depth + SOPOutline.Policy.firstLine) 层"
        }
        static let prepare = "保存选择并核对"
        static let progress = "本机已有创建记录。核对进度只读取当前来源和已同步的任务。"
        static let verify = "核对原文与进度"
        static let preparing = "正在处理当前操作…"
        static let next = "创建当前项…"
        static let submit = "确认创建"
        static let confirm = "在 OmniFocus 中创建这一项？"
        static let sent = "每次仅创建一项。发送标题及本行列出的受支持属性。关闭窗口后保留本机进度，已发出的请求可能仍会完成。"
        static let match = "确认已有任务…"
        static let matchTitle = "确认已在 OmniFocus 中核对该项？"
        static let matchAction = "记录核对结果"
        static let pasting = "粘贴 OmniFocus 任务链接"
        static let manual = "请在计划中心手动同步，在 OmniFocus 核实当前项并复制其任务链接。这里只记录已创建的任务，不会重发。"
        static let finish = "结束记录…"
        static let finishTitle = "结束本机创建记录？"
        static let finishAction = "结束记录"
        static let forget = "结束本轮操作，保留原文、已有任务和已核实的关联，供以后比对。"
        static let archiveLegacy = "旧版进度尚未核对原文。结束后仅保留已确认的回执，无法自动去重。再次导入前请逐项认领已有任务。也可取消并先核对原文。"
        static let done = "已逐项核对全部创建结果。"
        static let cancel = "取消"
        static let checkmark = "checkmark.circle.fill"
        static let current = "arrow.right.circle.fill"
        static let idle = "circle"
        static let confirmed = "已核实"
        static let waiting = "尚未创建"
        static let active = "当前项"
        static let reviewLimit: CGFloat = 92
        static let compactWidth: CGFloat = 470
        static let linkLimit = TaskLinkPolicy.remotePrefix.utf8.count + TaskLinkPolicy.maxID

        static func summary(_ run: SOPRun) -> String {
            "已核实 \(run.confirmed.count) / \(run.steps.count) 项"
        }
    }

    private struct Prompt: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let label: String
        let action: SOPSession.Action
    }

    /// Matching can inspect thousands of historical receipts. A result belongs
    /// only to the exact review and selection that requested it.
    struct SelectionCheck: Equatable, Sendable {
        let review: UUID
        let projects: [String]
        let selected: Set<Int>

        func evaluate(_ preview: SOPPreview, snapshot: SOPJournal.Snapshot?) async throws {
            guard let snapshot, let project = projects.first, projects.count == TaskFacetSelection.projectLimit,
                  !selected.isEmpty else { throw SOPPreview.selection }
            try await MaterialReviewPage.background {
                _ = try SOPSelection(preview: preview, project: project, selection: selected,
                                     binding: snapshot.binding(preview.source.key, project))
            }
        }
    }

    @ObservedObject var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: SOPSession
    private let recoveryOnly: Bool
    @UIState private var picker: TaskDocumentSnapshot?
    @UIState private var projectIDs: [String] = []
    @UIState private var selected = Set<Int>()
    @UIState private var assessment: (request: SelectionCheck, problem: String?)?
    @UIState private var link = ""
    @UIState private var showingChanges = false
    @UIState private var prompt: Prompt?

    init(model: Workspace, customer: OmniCustomerScope?, preview: SOPPreview? = nil,
         lockedProject: String? = nil, writer: OmniTaskWriter = .init(), reader: OmniPlanReader = .init()) {
        recoveryOnly = false
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        _session = StateObject(wrappedValue: SOPSession(model: model, customer: customer,
                                                       writer: writer, reader: reader, preview: preview, lockedProject: lockedProject))
    }

    init(session: SOPSession, recoveryOnly: Bool = false) {
        self.recoveryOnly = recoveryOnly
        model = session.model
        store = session.model.plans
        sync = session.model.omniRefresh
        _session = StateObject(wrappedValue: session)
    }

    private var unavailable: Bool {
        session.busy || session.accessLost || !model.companionEnabled || model.inProgress || model.omniWrites.busy ||
            sync.reading != nil || sync.requiresRefresh || store.issue != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Label(recoveryOnly ? SOPRecoverySheet.UI.heading : UI.heading, systemImage: UI.icon)
                    .font(.title3.bold())
                Spacer()
                if !recoveryOnly && session.lockedProject == nil && session.snapshot?.run == nil { pickerButton }
            }
            if session.busy {
                ProgressView(UI.preparing)
            } else {
                if let problem = session.problem {
                    Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled)
                }
                if recoveryOnly && session.snapshot?.run?.pending == nil {
                    if session.snapshot != nil {
                        Text(SOPRecoveryStatus.clear.message).foregroundStyle(.secondary)
                    }
                } else if let review = session.review, session.visible(review) {
                    if let run = review.run {
                        progress(review, run: run).id(review.id)
                    } else {
                        content(review).task(id: review.id) { await session.monitorComparison(review.id) }
                    }
                } else if let pending = session.snapshot?.run?.pending {
                    let needsSync = sync.requiresRefresh || SOPRecoveryStatus.needsSync(
                        pending, generation: store.generation, lastSync: store.lastSync)
                    Text(SOPRecoveryStatus(session.snapshot).message).font(.headline)
                    Text(SOPRecoverySheet.UI.check).foregroundStyle(.secondary)
                    if needsSync { Text(SOPRecoverySheet.UI.sync) }
                    Button(UI.verify) { session.start(.resume) }.disabled(unavailable)
                } else if session.snapshot?.run != nil {
                    Text(UI.progress).foregroundStyle(.secondary)
                    Button(UI.verify) { session.start(.resume) }.disabled(unavailable)
                } else if session.review != nil {
                    Text(UI.stale).foregroundStyle(.secondary)
                } else if session.problem == nil {
                    Text(session.lockedProject == nil ? UI.hint : UI.batchReturn).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if !recoveryOnly, session.mayFinish, let run = session.snapshot?.run, run.pending == nil, !session.busy {
                    Button(UI.finish) {
                        let legacy = run.lineage == nil && !run.confirmed.isEmpty && session.review == nil
                        prompt = Prompt(title: UI.finishTitle, message: legacy ? UI.archiveLegacy : UI.forget, label: UI.finishAction,
                                        action: .finish(run.id))
                    }.disabled(unavailable)
                }
                Spacer()
                Button(UI.close) {
                    session.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: UI.compactWidth, idealWidth: UI.width, maxWidth: UI.width)
        .frame(height: UI.height)
        .onAppear {
            if let project = session.lockedProject { projectIDs = [project] }
            session.open()
        }
        .onDisappear { session.cancel() }
        .onChange(of: store.generation) { prompt = nil; link = "" }
        .onChange(of: selected) { prompt = nil; link = "" }
        .onChange(of: model.companionEnabled) { prompt = nil; link = "" }
        .onChange(of: session.accessLost) { picker = nil; prompt = nil; link = "" }
        .alert(item: $prompt) { value in
            let action: () -> Void = {
                link = ""
                session.start(value.action)
            }
            let button: Alert.Button
            if case .finish = value.action {
                button = .destructive(Text(value.label), action: action)
            } else {
                button = .default(Text(value.label), action: action)
            }
            return Alert(title: Text(value.title), message: Text(verbatim: value.message),
                         primaryButton: button, secondaryButton: .cancel(Text(UI.cancel)))
        }
    }

    private var pickerButton: some View {
        Button(UI.select) {
            picker = .init(version: store.generation, shelves: model.shelves,
                           state: model.local, indexes: model.indexes)
        }
        .disabled(unavailable || session.snapshot == nil)
        .popover(item: $picker) { snapshot in
            TaskDocumentPicker(snapshot: snapshot, close: { picker = nil }, attach: { choice in
                guard store.generation == snapshot.version else { throw PlanArchivePolicy.stale }
                let entry = try snapshot.resolve(choice, in: model.shelves)
                picker = nil
                selected.removeAll()
                showingChanges = false
                link = ""
                projectIDs = []
                session.start(.choose(entry))
            })
        }
    }

    @ViewBuilder private func progress(_ review: SOPSession.Review, run: SOPRun) -> some View {
        let project = review.preview.projects.labels[run.project] ?? UI.stale
        HStack {
            Text(verbatim: project).font(.headline).lineLimit(UI.labelLines)
            Spacer()
            Text(UI.summary(run)).monospacedDigit().fixedSize()
        }
        Text(verbatim: review.preview.source.title).font(.callout).lineLimit(UI.labelLines)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(review.nodes) { node in
                        let current = review.next?.id == node.id
                        let done = run.steps.prefix(run.confirmed.count).contains { $0.position == node.id }
                        Label {
                            Text(verbatim: node.title).fontWeight(current ? .semibold : .regular)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: current ? UI.current : done ? UI.checkmark : UI.idle)
                                .foregroundStyle(current ? Color.accentColor : Color.secondary)
                        }
                        .accessibilityValue(current ? UI.active : done ? UI.confirmed : UI.waiting)
                        .accessibilityHint(UI.level(node))
                        .padding(.leading, min(CGFloat(node.depth) * UI.indent, UI.reviewLimit))
                        .id(node.id)
                    }
                }
            }
            .onAppear {
                if let id = review.next?.id { proxy.scrollTo(id, anchor: .center) }
            }
        }
        if let node = review.next {
            let detail = [project, UI.level(node), node.title].joined(separator: "\n")
            if let pending = run.pending {
                let needsSync = SOPRecoveryStatus.needsSync(pending, generation: store.generation,
                                                            lastSync: store.lastSync)
                Text(UI.manual).font(.callout).foregroundStyle(Ink.secondary)
                TextField(UI.pasting, text: Binding(get: { link }, set: { value in
                    link = value.utf8.count <= UI.linkLimit ? value : ""
                }))
                .autocorrectionDisabled()
                HStack {
                    Spacer()
                    Button(UI.match) {
                        prompt = Prompt(title: UI.matchTitle, message: [detail, link].joined(separator: "\n"),
                                        label: UI.matchAction,
                                        action: .match(review.id, link))
                    }
                    .disabled(unavailable || needsSync ||
                              (try? TaskLinkPolicy.taskID(link)).map(SOPRun.validID) != true)
                }
            } else if run.steps.count - run.confirmed.count > review.preview.projects.capacity {
                Text(PlanArchivePolicy.full.message).foregroundStyle(.red)
            } else {
                Text(UI.sent).font(.callout).foregroundStyle(Ink.secondary)
                HStack {
                    Text(verbatim: node.title).lineLimit(UI.labelLines)
                    Spacer()
                    Button(UI.next) {
                        prompt = Prompt(title: UI.confirm, message: detail, label: UI.submit,
                                        action: .submit(review.id))
                    }
                    .disabled(unavailable)
                }
            }
        } else {
            Text(UI.done).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func content(_ review: SOPSession.Review) -> some View {
        let preview = review.preview
        Text(verbatim: preview.source.title).font(.headline).lineLimit(UI.labelLines)
        HStack {
            Text(UI.project)
            OmniFacetPicker(options: preview.projects.options, selected: $projectIDs, kind: .project,
                            limit: TaskFacetSelection.projectLimit, requireProject: true,
                            projectLabels: preview.projects.labels)
                .disabled(session.lockedProject != nil)
                .onChange(of: projectIDs) {
                    showingChanges = false
                    selected.removeAll()
                    link = ""
                }
            if let project = projectIDs.first {
                Button(showingChanges && review.comparison?.project == project ? UI.steps : UI.changes) {
                    if showingChanges && review.comparison?.project == project { showingChanges = false }
                    else {
                        showingChanges = true
                        session.start(.compare(review.id, project))
                    }
                }.disabled(unavailable)
            }
        }
        if showingChanges, let comparison = review.comparison, comparison.project == projectIDs.first {
            SOPDifferenceView(difference: comparison.difference)
            let fresh = comparison.difference.rows.filter { $0.status == .added }.compactMap(\.position)
            HStack {
                Button(UI.additions) {
                    var required = Set(fresh)
                    for node in review.nodes.reversed() where required.contains(node.id) {
                        if let parent = node.parentID { required.insert(parent) }
                    }
                    selected = required
                    showingChanges = false
                }.disabled(fresh.isEmpty)
                Spacer()
            }
        } else {
            let request = SelectionCheck(review: review.id, projects: projectIDs, selected: selected)
            let current = assessment?.request == request
            selections(preview, issue: current ? assessment?.problem : nil)
            if let project = projectIDs.first, review.comparison?.project == project,
               selected.count == TaskFacetSelection.projectLimit, let position = selected.first,
               review.comparison?.difference.rows.contains(where: {
                   $0.position == position && $0.status == .added
               }) == true, let node = review.nodes.first(where: { $0.id == position }) {
                HStack {
                    TextField(UI.pasting, text: Binding(get: { link }, set: { newValue in
                        link = newValue.utf8.count <= UI.linkLimit ? newValue : ""
                    }))
                    Button(UI.bind) {
                        prompt = Prompt(title: UI.confirmBinding,
                                        message: [preview.projects.labels[project] ?? UI.stale, UI.level(node),
                                                  node.title, link].joined(separator: "\n"),
                                        label: UI.matchAction, action: .adopt(review.id, project, position, link))
                    }.disabled(unavailable || (try? TaskLinkPolicy.taskID(link)) == nil)
                }.help(UI.bindHint)
            }
            HStack {
                Spacer()
                Button(UI.prepare) { session.start(.begin(review.id, projectIDs, selected)) }
                    .disabled(unavailable || !current || assessment?.problem != nil)
                    .task(id: request) {
                        let problem: String?
                        do {
                            try await request.evaluate(preview, snapshot: session.snapshot)
                            problem = nil
                        } catch {
                            problem = error.localizedDescription
                        }
                        if !Task.isCancelled { assessment = (request, problem) }
                    }
            }
        }
    }

    @ViewBuilder private func selections(_ preview: SOPPreview, issue: String?) -> some View {
        if preview.outline.nodes.isEmpty { Text(UI.noActive).foregroundStyle(.secondary) }
        Text(UI.privacy).font(.callout).foregroundStyle(Ink.secondary)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                ForEach(preview.outline.nodes) { node in
                    Toggle(isOn: Binding(get: { selected.contains(node.id) }, set: { on in
                        if on { selected.insert(node.id) } else { selected.remove(node.id) }
                    })) {
                        Text(verbatim: node.title)
                            .fontWeight(node.kind == .heading ? .semibold : .regular)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                    .padding(.leading, min(CGFloat(node.depth) * UI.indent, UI.reviewLimit))
                    .accessibilityHint(UI.level(node))
                }
            }
        }
        Text(UI.count(selected.count, preview.outline.nodes.count, preview.outline.excludedSteps))
            .font(.callout).monospacedDigit()
        if !selected.isEmpty, let issue {
            Text(verbatim: issue).font(.caption).foregroundStyle(.red)
        }
    }
}
