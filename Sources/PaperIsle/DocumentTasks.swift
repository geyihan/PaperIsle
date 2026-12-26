import SwiftUI
import IsleCore

enum DocumentTaskUI {
    static let attach = "关联已有任务"
    static let selection = "将选中文字关联到任务…"
    static let pickerWidth: CGFloat = 358
    static let pickerHeight: CGFloat = 388
    static let stale = Problem("选区与已保存正文不一致，或存在多处相同文字。请保存后重新选择。")
    static let nameLines = 2

    /// Markdown offsets may differ from displayed offsets. Reuse an offset
    /// only for byte-identical text, otherwise require a unique displayed match.
    static func selection(in body: String, range: NSRange, entry: Entry) throws -> Clipping? {
        guard range.length > .zero else { return nil }
        guard body.utf8.elementsEqual(entry.doc.body.utf8),
              let indices = Range(range, in: body) else { throw stale }
        let page = ReadingPage(entry: entry, sourceID: nil)
        if page.text.utf8.elementsEqual(body.utf8) {
            return try ClippingAnchor.capture(entry: entry, page: page, selection: range)
        }
        let text = String(body[indices]).clean
        guard !text.isEmpty, let match = page.text.range(of: text, options: .literal),
              page.text.range(of: text, options: [.literal, .backwards]) == match else { throw stale }
        return try ClippingAnchor.capture(entry: entry, page: page, selection: NSRange(match, in: page.text))
    }
}

extension Workspace {
    func attachMaterial(_ task: PlanItem, entry: Entry, anchor: Clipping?, version: UUID) throws {
        guard !inProgress, canSwitchEditor, isTaskSourceCurrent(entry), panel == nil,
              task.origin != .omniFocus || omniEnabled,
              try plans.preferences.workScope.resolve(catalog: omniEnabled ? plans.catalog : nil).includes(task)
        else { throw ExistingTaskLink.staleDocument }
        if let anchor {
            guard entry.id == anchor.key, entry.doc.modified == anchor.modified,
                  ClippingAnchor.locate(anchor, entry: entry, page: ReadingPage(entry: entry, sourceID: anchor.sourceID)) != nil
            else { throw TaskLinkArchivePolicy.invalidAnchor }
        }
        try plans.setMaterial(.init(key: entry.id, anchor: anchor), on: task, linked: true, version: version)
    }
}

struct DocumentTasks: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let entry: Entry
    let selection: () throws -> Clipping?
    let close: () -> Void
    @UIState private var picking = false
    @UIState private var anchor: Clipping?
    @UIState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Button("新建任务", systemImage: "plus") {
                perform {
                    let clip = try selection()
                    close()
                    model.planDocument(entry, anchor: clip)
                }
            }
            Button(DocumentTaskUI.attach, systemImage: "link") {
                perform { anchor = try selection(); picking = true }
            }
            .popover(isPresented: $picking) {
                DocumentTaskPicker(model: model, store: store, entry: entry, anchor: anchor) { picking = false }
            }
            Text("选择已保存的正文可关联到段落。").font(.caption).foregroundStyle(Ink.secondary)
            Divider()
            if let problem = problem ?? store.issue { Text(problem).font(.caption).foregroundStyle(.red) }
            let ids = Set(store.materialIndex.tasks(for: entry.id))
            let scope = try? store.preferences.workScope.resolve(catalog: model.omniEnabled ? store.catalog : nil)
            let tasks = store.items.filter { ids.contains($0.id) && ($0.origin != .omniFocus || model.omniEnabled) && scope?.includes($0) == true }
            if tasks.isEmpty {
                Text("当前工作范围没有关联任务").font(.callout).foregroundStyle(Ink.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                        group("未完成", tasks.filter { $0.status == .todo || $0.status == .doing })
                        group("已完成", tasks.filter { $0.status == .done })
                        group("已取消", tasks.filter { $0.status == .cancelled })
                    }
                }
            }
            Spacer(minLength: .zero)
        }.padding(WritingLayout.gap)
        .disabled(model.inProgress || store.issue != nil)
        .onAppear { store.reload() }
    }

    @ViewBuilder private func group(_ label: String, _ tasks: [PlanItem]) -> some View {
        if !tasks.isEmpty {
            Text("\(label) · \(tasks.count)").font(.headline)
            ForEach(tasks) { task in
                let version = store.generation
                HStack(spacing: MistLayout.gap) {
                    Button {
                        perform {
                            try store.checkRevision(version)
                            guard store.items.contains(task) else { throw PlanArchivePolicy.stale }
                            close()
                            model.showPlans(seed: task, inspecting: true)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            Text(verbatim: task.title).lineLimit(DocumentTaskUI.nameLines)
                            Text(verbatim: task.project?.fullName ?? task.origin.label)
                                .font(.caption).lineLimit(1).foregroundStyle(Ink.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if let link = task.materials?.first(where: { $0.key == entry.id }) {
                        IconButton("minus.circle", "解除此资料关联") {
                            perform { try store.setMaterial(link, on: task, linked: false, version: version) }
                        }
                    } else { Text("来源").font(.caption).foregroundStyle(Ink.secondary) }
                }
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            guard model.canSwitchEditor, model.isTaskSourceCurrent(entry) else { throw ExistingTaskLink.busy }
            problem = nil
            try action()
        } catch { problem = error.localizedDescription }
    }
}

struct DocumentTaskPicker: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let entry: Entry
    let anchor: Clipping?
    let close: () -> Void
    @UIState private var query = ""
    @UIState private var problem: String?

    var body: some View {
        let version = store.generation
        let catalog = model.omniEnabled ? store.catalog : nil
        let scope = try? store.preferences.workScope.resolve(catalog: catalog)
        let term = query.clean
        let valid = (try? PlanPolicy.checkInput(query, "任务搜索", limit: Policy.maxQuery)) != nil
        let linked = Set(store.materialIndex.tasks(for: entry.id))
        let candidates = valid ? store.items.filter {
            !linked.contains($0.id) && $0.canAddMaterials && ($0.materials?.count ?? .zero) < MaterialPolicy.perTask &&
            scope?.includes($0) == true &&
            ($0.origin != .omniFocus || (model.omniEnabled && ExistingTaskLink.canAttach($0, catalog: catalog))) &&
            (term.isEmpty || $0.title.localizedCaseInsensitiveContains(term) ||
                $0.project?.fullName.localizedCaseInsensitiveContains(term) == true)
        } : []
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(DocumentTaskUI.attach).font(.headline)
            Text(verbatim: anchor?.quote ?? entry.doc.title).font(.callout).foregroundStyle(Ink.secondary).lineLimit(2)
            TextField("搜索任务或项目", text: $query)
            if !valid { Text("请输入有效的单行搜索词。").foregroundStyle(.red) }
            if let issue = problem ?? store.issue { Text(issue).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    if candidates.isEmpty { Text("没有可关联的任务").foregroundStyle(Ink.secondary) }
                    ForEach(candidates) { task in
                        Button {
                            do {
                                try model.attachMaterial(task, entry: entry, anchor: anchor, version: version)
                                close()
                            } catch { problem = error.localizedDescription }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: task.title).lineLimit(2)
                                Text(verbatim: [task.origin.label, task.project?.fullName].compactMap { $0 }
                                    .joined(separator: PlanPolicy.separator)).font(.caption).foregroundStyle(Ink.secondary)
                            }.padding(MistLayout.gap).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            Button("取消", action: close).keyboardShortcut(.cancelAction)
        }.padding().frame(width: DocumentTaskUI.pickerWidth, height: DocumentTaskUI.pickerHeight)
    }
}
