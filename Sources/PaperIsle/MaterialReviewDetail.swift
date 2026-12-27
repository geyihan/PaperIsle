import SwiftUI
import IsleCore

struct MaterialReviewDetail: View {
    typealias UI = MaterialReviewUI
    typealias Work = @MainActor () async throws -> Void
    private enum Preview: Identifiable {
        case create(PlanItem, MaterialReviewIndex.Link)
        case attach(SemanticResults.Hit, MaterialReviewSuggestions)

        var id: String {
            switch self {
            case .create(let task, _): task.id.uuidString
            case .attach(let hit, _): hit.id.link
            }
        }
    }

    @ObservedObject var model: Workspace
    let session: MaterialReviewSession
    let option: UI.Option
    let perform: (String, @escaping Work) -> Void
    @UIState private var preview: Preview?
    @UIState private var confirmStop = false
    @UIState private var keep = false
    @UIState private var library: UUID?
    @UIState private var search: UUID?
    @UIState private var results: MaterialReviewSuggestions?
    @UIState private var errorText: String?

    private var index: MaterialReviewIndex { session.page.index }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                Text(option.title).font(.headline).textSelection(.enabled)
                if let row = option.row {
                    association(row)
                } else if case .task(let id) = option.id, let item = index.taskByID[id] {
                    recommendation(item)
                }
                if let errorText { Text(errorText).foregroundStyle(.red) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(item: $preview) { item in
            switch item {
            case .create(let task, let link):
                return Alert(title: Text("创建本机复核任务？"),
                    message: Text("\(task.title)\n未排期，关联当前资料。不会写回 OmniFocus，也不会确认本次更新。"),
                    primaryButton: .default(Text("创建")) {
                        perform("已创建未排期的本机复核任务。") { try await session.createTask(for: link, in: model) }
                    }, secondaryButton: .cancel())
            case .attach(let hit, let result):
                return Alert(title: Text("添加到补充资料？"),
                    message: Text("将《\(hit.source.title)》关联到“\(result.task.title)”。只修改本机计划。"),
                    primaryButton: .default(Text("添加")) {
                        perform("已添加补充资料，可在全部关联中查看。") {
                            try await session.attach(hit.id, from: result, in: model)
                        }
                    }, secondaryButton: .cancel())
            }
        }
    }

    @ViewBuilder private func association(_ row: MaterialReviewPage.Row) -> some View {
        let link = row.id
        Text(index.name(link.owner)).font(.subheadline)
        if case .project(let id) = link.owner {
            let members = index.members[id] ?? []
            Text("项目资料 · 关联 \(members.count) 项任务").foregroundStyle(.secondary)
            DisclosureGroup("查看项目任务") {
                LazyVStack(alignment: .leading) {
                    ForEach(members, id: \.self) { task in Text(index.taskByID[task]?.title ?? PlanPolicy.unknown) }
                }
            }
        }
        if let entry = index.entries[link.key] {
            let scope = link.role == .primary ? "主来源" : (link.role == .supplement ? "补充资料" : "项目")
            Text("\(scope) · \(entry.library.name) · \(entry.mode.label)").foregroundStyle(.secondary)
            Button("打开原文") {
                perform("已打开原文。") { try await session.reveal(link, in: model) }
            }
            Divider()
            Text(row.state.rawValue).font(.headline)
            if let previous = row.baseline {
                Text("上次核对 \(previous.date.formatted())").font(.caption)
                if previous.text != nil { Text("本机保留了上次正文").foregroundStyle(.secondary) }
            }
            if row.state == .limited {
                Text(MaterialReviewPolicy.limited.message)
            } else {
                if entry.mode == .local, MaterialVersion.split(entry.doc.body) != nil {
                    Toggle("为下次对照保留本次正文（仅本机）", isOn: $keep)
                }
                if row.state != .current || keep != (row.baseline?.text != nil) {
                    Button(row.state == .untracked ? "开始跟踪" : "确认当前版本") {
                        perform("已保存当前核对基准。") { try await session.save(.confirm(link, keepText: keep), in: model) }
                    }
                }
                if row.state == .changed {
                    Button("创建复核任务…") {
                        do { preview = .create(try session.page.reviewTask(for: link), link) }
                        catch { errorText = error.localizedDescription }
                    }
                }
            }
            if row.baseline != nil {
                Button("停止跟踪…", role: .destructive) { confirmStop = true }
                .confirmationDialog("停止跟踪并清除此关联的基准和旧正文？", isPresented: $confirmStop) {
                    Button("停止跟踪", role: .destructive) {
                        perform("已停止跟踪，原关联已保留。") { try await session.save(.stop(link), in: model) }
                    }
                }
            }
            if row.state == .changed, let before = row.baseline, let current = row.version {
                changes(MaterialReviewDiff(before: before, current: current, entry: entry))
            }
        } else {
            Text("资料未挂载、已失效或尚未稳定。请检查知识库后刷新。").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func changes(_ diff: MaterialReviewDiff) -> some View {
        Divider()
        if diff.titleChanged { Text("标题已修改") }
        if diff.sourcesChanged { Text("原件、顺序或提取内容已修改") }
        if diff.bodyChanged && !diff.detailed { Text("正文字节已变化，无法逐行展示。请核对换行格式或打开原文。") }
        if diff.detailed {
            Text("正文 · 移除 \(diff.removed.count) 行，新增 \(diff.inserted.count) 行").font(.headline)
            LazyVStack(alignment: .leading) {
                ForEach(diff.removed, id: \.number) { line in
                    Text("− 旧 \(line.number)　\(line.text ?? "未保留旧正文")").foregroundStyle(.red)
                }
                ForEach(diff.inserted, id: \.number) { line in
                    Text("+ 新 \(line.number)　\(line.text ?? "")").foregroundStyle(.primary)
                }
            }.textSelection(.enabled)
        }
    }

    @ViewBuilder private func recommendation(_ task: PlanItem) -> some View {
        Text(option.detail).foregroundStyle(.secondary)
        let shelves = model.shelves.filter { $0.mode != .example && !session.stamp.blocked.contains($0.id) }
        Picker("知识库", selection: $library) {
            Text("选择知识库").tag(UUID?.none)
            ForEach(shelves) { shelf in Text(shelf.displayName).tag(Optional(shelf.id)) }
        }
        .onChange(of: library) { _, _ in results = nil; search = nil; errorText = nil }
        Text("仅在本机按任务标题检索，排除已关联资料。").font(.caption)
        if !task.canAddMaterials || (task.materials?.count ?? 0) >= MaterialPolicy.perTask {
            Text(MaterialPolicy.limit.message)
        } else {
            HStack {
                Button("查找资料") { search = UUID() }.disabled(library == nil || search != nil)
                if search != nil { ProgressView().controlSize(.small) }
            }
            .task(id: search) { [search, library] in
                guard let search, let library else { return }
                results = nil
                errorText = nil
                do {
                    let value = try await session.suggestions(for: MaterialReviewIndex.owner(task), library: library, in: model)
                    if self.search == search && !Task.isCancelled { results = value }
                } catch {
                    if self.search == search && !Task.isCancelled { errorText = error.localizedDescription }
                }
                if self.search == search { self.search = nil }
            }
        }
        if let results, results.library == library {
            let page = results.results
            Text("检索词 · \(results.query)").font(.caption)
            if page.usedFallback { Text("部分内容使用字词匹配。").font(.caption) }
            if page.truncated || page.omitted > 0 || page.limitedResults {
                Text("已检查 \(page.inspected) 篇资料，仅显示部分片段和靠前结果。").font(.caption)
            }
            if page.hits.isEmpty { Text("未找到匹配的补充资料。") }
            ForEach(page.hits) { hit in
                Divider()
                Text(hit.source.title).font(.headline)
                Text(MaterialReviewSuggestions.method(hit)).foregroundStyle(.secondary)
                Text(hit.excerpt.text).lineLimit(UI.lines).textSelection(.enabled)
                Button("添加补充资料…") { preview = .attach(hit, results) }
            }
        }
    }
}
