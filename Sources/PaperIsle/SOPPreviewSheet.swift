import SwiftUI
import IsleCore
import OSLog

struct SOPPreviewSheet: View {
    enum UI {
        static let title = "从 SOP 大纲创建任务树…"
        static let heading = "SOP 项目树预览"
        static let select = "选择文档…"
        static let hint = "选择已保存的 Markdown 正文。只预览标题和列表，跳过已勾选的分支。"
        static let privacy = "勾选步骤及其所有上级。保存选择仅记录本机进度，之后需逐项确认发送标题。"
        static let project = "目标项目"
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
        static let sent = "每次仅创建一项。关闭窗口后保留本机进度，已发出的请求可能仍会完成。"
        static let match = "确认已有任务…"
        static let matchTitle = "确认已在 OmniFocus 中核对该项？"
        static let matchAction = "记录核对结果"
        static let pasting = "粘贴 OmniFocus 任务链接"
        static let manual = "请在计划中心手动同步，在 OmniFocus 核实当前项并复制其任务链接。这里只记录已创建的任务，不会重发。"
        static let pending = "创建结果待核实，不能重复提交或结束记录。"
        static let finish = "结束记录…"
        static let finishTitle = "结束本机创建记录？"
        static let finishAction = "结束记录"
        static let forget = "结束后无法继续这份记录。保留原文和已创建的任务，重新导入可能产生重复项。"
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

    @ObservedObject var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: SOPSession
    @UIState private var picker: TaskDocumentSnapshot?
    @UIState private var projectIDs: [String] = []
    @UIState private var selected = Set<Int>()
    @UIState private var link = ""
    @UIState private var prompt: Prompt?

    init(model: Workspace, customer: OmniCustomerScope?, preview: SOPPreview? = nil,
         writer: OmniTaskWriter = .init(), reader: OmniPlanReader = .init()) {
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        _session = StateObject(wrappedValue: SOPSession(model: model, customer: customer,
                                                       writer: writer, reader: reader, preview: preview))
    }

    init(session: SOPSession) {
        model = session.model
        store = session.model.plans
        sync = session.model.omniRefresh
        _session = StateObject(wrappedValue: session)
    }

    private var unavailable: Bool {
        session.busy || !model.companionEnabled || model.inProgress || model.omniWrites.busy ||
            sync.reading != nil || sync.requiresRefresh || store.issue != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Label(UI.heading, systemImage: UI.icon).font(.title3.bold())
                Spacer()
                if session.snapshot?.run == nil { pickerButton }
            }
            if session.busy {
                ProgressView(UI.preparing)
            } else {
                if let problem = session.problem {
                    Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled)
                }
                if let review = session.review, session.visible(review) {
                    if let run = review.run {
                        progress(review, run: run).id(review.id)
                    } else {
                        content(review.preview)
                        HStack {
                            Spacer()
                            Button(UI.prepare) {
                                session.start(.begin(review.id, projectIDs, selected))
                            }
                            .disabled(unavailable || selectionProblem(review.preview) != nil)
                        }
                    }
                } else if let run = session.snapshot?.run {
                    Text(run.pending == nil ? UI.progress : UI.pending).foregroundStyle(.secondary)
                    Button(UI.verify) { session.start(.resume) }.disabled(unavailable)
                } else if session.review != nil {
                    Text(UI.stale).foregroundStyle(.secondary)
                } else if session.problem == nil {
                    Text(UI.hint).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if let run = session.snapshot?.run, run.pending == nil, !session.busy {
                    Button(UI.finish) {
                        prompt = Prompt(title: UI.finishTitle, message: UI.forget, label: UI.finishAction,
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
        .onAppear { session.open() }
        .onDisappear { session.cancel() }
        .onChange(of: store.generation) { prompt = nil; link = "" }
        .onChange(of: model.companionEnabled) { prompt = nil; link = "" }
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
                        let done = run.next.map { node.id < $0.position } ?? true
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
            if run.pending != nil {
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
                    .disabled(unavailable || (try? TaskLinkPolicy.taskID(link)).map(SOPRun.validID) != true)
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

    @ViewBuilder private func content(_ preview: SOPPreview) -> some View {
        Text(verbatim: preview.source.title).font(.headline).lineLimit(UI.labelLines)
        HStack {
            Text(UI.project)
            OmniFacetPicker(options: preview.projects.options, selected: $projectIDs, kind: .project,
                            limit: TaskFacetSelection.projectLimit, requireProject: true,
                            projectLabels: preview.projects.labels)
        }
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
        if !selected.isEmpty {
            if let reason = selectionProblem(preview) {
                Text(verbatim: reason).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func selectionProblem(_ preview: SOPPreview) -> String? {
        do {
            _ = try preview.selected(projectIDs: projectIDs, nodes: selected)
            return nil
        } catch { return error.localizedDescription }
    }
}
