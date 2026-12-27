import SwiftUI
import IsleCore

struct ProjectTemplateSheet: View {
    enum UI {
        static let title = "项目模板与配套资料…"
        static let heading = "项目模板"
        static let choose = "从已保存文档载入…"
        static let remove = "移除目标"
        static let add = "加入批次"
        static let target = "目标项目"
        static let queue = "批次"
        static let back = "返回编辑"
        static let destination = "保存位置"
        static let noLibrary = "没有可写知识库"
        static let preview = "按所选项目分别生成，预览不会写入资料或创建任务。"
        static let save = "保存当前资料…"
        static let link = "关联到项目…"
        static let linked = "已关联"
        static let close = "关闭"
        static let start = "确认"
        static let tasks = "批次任务树…"
        static let cancel = "取消"
        static let width: CGFloat = 742, compact: CGFloat = 572, height: CGFloat = 588
        static let limit = 2
    }
    private struct Prompt: Identifiable {
        let id: UUID
        let destination: Mount
        let confirmation: ProjectTemplateWorkspace.Confirmation
        let linking: Bool
        let message: String
    }
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @StateObject private var session: ProjectTemplateWorkspace
    @UIState private var pattern = ProjectTemplate.example
    @UIState private var name = ""
    @UIState private var start = Date()
    @UIState private var picker: TaskDocumentSnapshot?
    @UIState private var selected: [String] = []
    @UIState private var queue: [String] = []
    @UIState private var showingTasks = false
    @UIState private var discarding = false
    @UIState private var prompt: Prompt?

    init(model: Workspace, customer: OmniCustomerScope?) {
        self.model = model
        store = model.plans
        _session = StateObject(wrappedValue: ProjectTemplateWorkspace(model, customer: customer))
    }

    private var ids: [String] { queue + selected.filter { !queue.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(UI.heading).font(.title3.bold())
                Spacer()
                if session.busy { ProgressView().controlSize(.small) }
                if session.batch == nil && !session.revoked { load.disabled(session.busy) }
            }
            if let issue = session.issue { Text(verbatim: issue).foregroundStyle(.red).lineLimit(UI.limit) }
            if let scope = session.directory, !session.revoked {
                Group {
                    if let batch = session.batch { preview(batch, scope) }
                    else { editor(scope) }
                }.disabled(session.busy)
            } else if !session.revoked { ProgressView() }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if session.batch != nil {
                    Button(UI.tasks) { showingTasks = true }
                        .disabled(session.busy || !canStartTrees)
                    Button(UI.back) {
                        if session.pendingNotes { discarding = true } else { session.reset() }
                    }.disabled(session.busy)
                    .confirmationDialog("已保存的资料尚未全部关联。返回后保留笔记，结束本批预览。", isPresented: $discarding, titleVisibility: .visible) {
                        Button(UI.back) { session.reset() }
                        Button(UI.cancel, role: .cancel) {}
                    }
                }
                Spacer()
                Button(UI.close) { session.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: UI.compact, idealWidth: UI.width, maxWidth: UI.width)
        .frame(height: UI.height)
        .task(id: store.generation) { await session.watch() }
        .onChange(of: session.revoked) { picker = nil; prompt = nil; showingTasks = false }
        .onChange(of: store.generation) { picker = nil; prompt = nil }
        .onChange(of: session.taskDestination) {
            if session.taskDestination == nil { showingTasks = false }
        }
        .onDisappear { session.cancel() }
        .sheet(isPresented: $showingTasks) {
            if let batch = session.batch, let destination = session.taskDestination {
                SOPBatchSheet(model: model, customer: session.customer, batch: batch, library: destination.id,
                              expectedMount: destination)
            }
        }
        .alert(item: $prompt) { confirmation in
            Alert(title: Text(confirmation.linking ? UI.link : UI.save),
                  message: Text(verbatim: confirmation.message),
                  primaryButton: .default(Text(UI.start)) {
                      session.commit(confirmation.id, linking: confirmation.linking, destination: confirmation.destination,
                                     confirming: confirmation.confirmation)
                  }, secondaryButton: .cancel(Text(UI.cancel)))
        }
    }

    private var canStartTrees: Bool {
        session.taskDestination != nil && session.batch?.entries.contains { entry in
            guard let first = entry.template.documents.first else { return false }
            return session.notes[first.id]?.saved != nil
        } == true
    }

    @Environment(\.dismiss) private var dismiss
    private var load: some View {
        Button(UI.choose) {
            picker = .init(version: store.generation, shelves: model.shelves,
                           state: model.local, indexes: model.indexes)
        }.popover(item: $picker) { snapshot in
            TaskDocumentPicker(snapshot: snapshot, close: { picker = nil }, attach: { target in
                guard store.generation == snapshot.version else { throw PlanArchivePolicy.stale }
                let entry = try snapshot.resolve(target, in: model.shelves)
                picker = nil
                session.load(entry) { pattern = $0 }
            })
        }
    }

    @ViewBuilder private func editor(_ scope: SOPProjects) -> some View {
        HStack {
            Text(UI.target)
            OmniFacetPicker(options: scope.options, selected: $selected, kind: .project,
                            limit: TaskFacetSelection.projectLimit, requireProject: true, projectLabels: scope.labels)
            Button(UI.add) {
                if let id = selected.first, !queue.contains(id) { queue.append(id) }
                selected = []
            }.disabled(selected.isEmpty || queue.count >= ProjectTemplateBatch.Rule.limit)
            if !queue.isEmpty {
                Menu("\(UI.queue) (\(queue.count))") {
                    ForEach(queue, id: \.self) { id in
                        Button("\(UI.remove) · \(scope.labels[id] ?? UI.target)") { queue.removeAll { $0 == id } }
                    }
                }.fixedSize()
            }
        }
        Text(UI.preview).foregroundStyle(.secondary).font(.callout)
        Text(verbatim: ProjectAutomation.unavailable).foregroundStyle(.secondary).font(.caption)
        ProjectTemplateEditor(pattern: $pattern, customer: $name, start: $start) {
            session.generate(ids: ids, pattern: pattern, name: name, start: start)
        }
    }

    @ViewBuilder private func preview(_ batch: ProjectTemplateBatch, _ scope: SOPProjects) -> some View {
        Picker(UI.target, selection: $session.project) {
            ForEach(batch.entries) { row in
                Text(verbatim: scope.labels[row.id] ?? row.project.fullName).tag(Optional(row.id))
            }
        }.onChange(of: session.project) { session.selected = session.page?.template.documents.first?.id }
        if let page = session.page {
            ProjectTemplatePreview(documents: page.template.documents, selected: $session.selected)
            HStack {
                Picker(UI.destination, selection: $session.library) {
                    if model.writable.isEmpty { Text(UI.noLibrary).tag(UUID?.none) }
                    ForEach(model.writable) { shelf in Text(verbatim: shelf.displayName).tag(Optional(shelf.id)) }
                }.disabled(!session.notes.isEmpty)
                if let output = session.output, let shelf = model.writable.first(where: { $0.id == session.library }) {
                    let note = session.notes[output.id]
                    if note?.linked == true {
                        Text(UI.linked).foregroundStyle(.secondary)
                    } else {
                        let linking = note?.saved != nil
                        Button(linking ? UI.link : UI.save) {
                            let label = scope.labels[page.id] ?? page.project.fullName
                            let confirmation = ProjectTemplateWorkspace.Confirmation(version: store.generation,
                                                                                  revision: shelf.library.revision)
                            prompt = Prompt(id: output.id, destination: shelf.mount, confirmation: confirmation,
                                            linking: linking,
                                            message: [label, shelf.displayName, output.title].joined(separator: "\n"))
                        }
                    }
                }
            }
        }
    }
}
