import SwiftUI
import IsleCore
import OSLog

private enum TagLayout {
    static let width: CGFloat = 742
    static let height: CGFloat = 480
    static let sidebarWidth: CGFloat = 212
    static let inset: CGFloat = 16
    static let gap: CGFloat = 10
    static let compact: CGFloat = 4
    static let pickerWidth: CGFloat = 254
    static let pickerHeight: CGFloat = 248
    static let selectedLines = 2
    static let stale = "原知识库已断开、切换权限或更新。请关闭后重新打开标签管理。"
    static let warning = "智能文件夹、已存搜索和模板中的标签条件保持原样。"
}

struct TagCenter: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @UIState private var search = ""
    @UIState private var list: TagList?
    @UIState private var selected: String?
    @UIState private var review: TagPlan?
    @UIState private var confirming = false
    @UIState private var scanning = false
    @UIState private var issue: String?

    private typealias Layout = TagLayout
    private var current: Bool {
        model.shelves.contains { $0.mount == shelf.mount && $0.library.revision == shelf.library.revision }
    }
    private var tags: [LibraryTagCount] { model.indexes[shelf.id]?.tags ?? [] }
    private var stable: Bool { current && !model.inProgress && !scanning }
    private var visible: TagList? { list?.query == search ? list : nil }

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Text("标签管理").font(.title2.weight(.semibold))
                Text(shelf.displayName).lineLimit(1).help(shelf.library.root.path)
                Spacer()
                if !shelf.mode.writable { Text("只读").foregroundStyle(Ink.secondary) }
                Text("\(tags.count) 个标签 · \(shelf.library.documents.count) 篇文档")
                    .foregroundStyle(Ink.secondary).fixedSize()
            }.padding(Layout.inset)
            Divider()
            if !current {
                BlankState(symbol: "exclamationmark.triangle", title: "无法继续", detail: Layout.stale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tags.isEmpty {
                BlankState(symbol: "number", title: "本库暂无标签", detail: "保存带标签的文档后，标签会自动出现在这里。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: .zero) {
                    sidebar.frame(width: Layout.sidebarWidth).disabled(review != nil || !stable)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity).disabled(!stable)
                }
            }
            Divider()
            HStack {
                if !current {
                    Spacer()
                } else if let issue {
                    Text(issue).font(.callout).foregroundStyle(Ink.accent).textSelection(.enabled)
                } else if review != nil {
                    Text(Layout.warning).font(.callout).foregroundStyle(Ink.secondary)
                } else {
                    Text("统计和修改覆盖当前知识库的全部目录。").font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if scanning || model.inProgress { ProgressView().controlSize(.small) }
                if let review, current {
                    Button("返回") { self.review = nil; issue = nil }.keyboardShortcut(.cancelAction)
                    Button(review.action) { confirming = true }.themedPrimary()
                } else {
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }.padding(Layout.inset).disabled(model.inProgress || scanning)
        }
        .frame(width: Layout.width, height: Layout.height)
        .interactiveDismissDisabled(model.inProgress || scanning)
        .onChange(of: selected) { _, _ in issue = nil }
        .onChange(of: search) { _, _ in issue = nil }
        .alert("确认" + (review?.action ?? "修改标签"), isPresented: $confirming, presenting: review) { plan in
            Button("取消", role: .cancel) {}
            Button(plan.action, role: plan.kind == .rename ? nil : .destructive) { commit(plan) }
        } message: { plan in
            Text("「\(shelf.displayName)」· \(plan.summary)\n将修改 \(plan.updates.count) 篇文档的标签，保留正文、原件和文档修改时间。")
        }
        .task(id: search) {
            let query = search, tags = tags
            let input = await TagList.filter(tags, query: query)
            guard !Task.isCancelled, query == search else { return }
            list = input
            let preferred = selected ?? model.filters.tag.map(Organization.key)
            selected = input.matching.first(where: { $0.id == preferred })?.id ?? input.matching.first?.id
        }
    }

    private var sidebar: some View {
        VStack(spacing: .zero) {
            TextField("查找标签", text: $search).textFieldStyle(.roundedBorder)
                .padding(Layout.gap)
            if let visible {
                if let error = visible.error {
                    Text(error).font(.callout).foregroundStyle(Ink.accent).padding(Layout.gap)
                    Spacer()
                } else {
                    List(visible.matching, selection: $selected) { row in
                        HStack {
                            Text(row.name).lineLimit(1).help(row.name)
                            Spacer(minLength: .zero)
                            Text("\(row.count)").font(.callout.monospacedDigit()).fixedSize()
                        }.padding(.vertical, Layout.compact).tag(row.id)
                    }.listStyle(.sidebar)
                }
            } else {
                Spacer()
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let review {
            TagReview(plan: review, library: shelf.library, index: model.indexes[shelf.id])
        } else if let visible {
            if let row = visible.matching.first(where: { $0.id == selected }) {
                TagInspector(model: model, shelf: shelf, tag: row, tags: tags, inspect: inspect)
                    .id(row.id)
            } else {
                Text(visible.matching.isEmpty ? "没有匹配的标签" : "选择左侧标签查看文档").foregroundStyle(Ink.secondary)
            }
        } else { ProgressView().controlSize(.small) }
    }

    private func inspect(_ change: LibraryChange) {
        guard stable, shelf.mode.writable, review == nil else { return }
        issue = nil
        scanning = true
        let library = shelf.library
        Task {
            defer { scanning = false }
            do {
                let plan = try await Task.detached(priority: .userInitiated) {
                    try TagPlan(change, in: library)
                }.value
                guard current, !model.inProgress else { throw Problem(Layout.stale) }
                review = plan
            } catch {
                Desktop.log.error("Tag preview rejected")
                issue = error.localizedDescription
            }
        }
    }

    private func commit(_ plan: TagPlan) {
        guard stable, shelf.mode.writable, plan.updates == review?.updates else { return }
        issue = nil
        Task {
            do {
                guard current else { throw Problem(Layout.stale) }
                try await model.organize(plan.change, in: shelf.library)
                Desktop.log.info("Tag change committed, documents: \(plan.updates.count, privacy: .public)")
            } catch {
                Desktop.log.error("Tag change failed")
                issue = error.localizedDescription
            }
        }
    }
}

struct TagList: Sendable {
    let query: String
    let matching: [LibraryTagCount]
    let error: String?

    static func filter(_ tags: [LibraryTagCount], query: String, excluding source: String? = nil) async -> Self {
        guard query.utf8.count <= ReadingPolicy.maxQueryBytes, query.count <= Policy.maxQuery,
              query.rangeOfCharacter(from: .controlCharacters) == nil else {
            return Self(query: query, matching: [], error: "查询过长或包含控制字符。")
        }
        let key = Organization.key(query)
        let rows = key.isEmpty && source == nil ? tags : tags.filter {
            !Task.isCancelled && $0.id != source && (key.isEmpty || $0.id.contains(key))
        }
        return Self(query: query, matching: rows, error: nil)
    }
}

private extension TagPlan {
    var action: String {
        switch kind {
        case .rename: return "重命名标签"
        case .merge: return "合并标签"
        case .delete: return "移除标签"
        }
    }

    var summary: String {
        guard let destination else { return "从本库移除「\(source)」" }
        return kind == .merge ? "将「\(source)」合并到「\(destination)」" : "将「\(source)」改为「\(destination)」"
    }
}

private struct TagInspector: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let tag: LibraryTagCount
    let tags: [LibraryTagCount]
    let inspect: (LibraryChange) -> Void
    @UIState private var target = ""
    @UIState private var picking = false
    @UIState private var documents: [Document]?
    private typealias Layout = TagLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(tag.name).lineLimit(1).font(.headline).help(tag.name)
                Text("\(tag.count) 篇").foregroundStyle(Ink.secondary)
                Spacer()
                Button("在库中筛选") {
                    model.panel = nil
                    model.setScope(.library(shelf.id))
                    model.chooseTag(tag.name)
                }
            }
            if shelf.mode.writable { editing }
            Divider()
            if let documents {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .zero) {
                        ForEach(documents) { doc in
                            Button {
                                model.panel = nil
                                model.navigate(.init(library: shelf.id, document: doc.id))
                            } label: {
                                TagDocument(doc: doc, index: model.indexes[shelf.id])
                                    .padding(.vertical, Layout.compact)
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(Layout.inset)
        .task(id: tag.id) {
            let rows = await Self.matching(tag.id, in: shelf.library)
            if !Task.isCancelled { documents = rows }
        }
    }

    nonisolated private static func matching(_ key: String, in library: Library) async -> [Document] {
        library.documents.filter { doc in
            !Task.isCancelled && doc.tags.contains { Organization.key($0) == key }
        }
    }

    private var editing: some View {
        HStack {
            TextField("新名称", text: $target)
                .help("输入已有名称将预览合并效果")
            Button("预览修改…") { inspect(.renameTag(tag.name, target)) }
                .disabled(target.clean.isEmpty)
            Button("合并到…") { picking = true }
                .disabled(tags.count <= 1)
                .popover(isPresented: $picking) {
                    TagDestination(tags: tags, source: tag.id) { other in
                        picking = false
                        inspect(.renameTag(tag.name, other))
                    }
                }
            Button("移除…") { inspect(.deleteTag(tag.name)) }
                .help("从本库所有文档移除这个标签，保留文档")
        }
    }
}

private struct TagDestination: View {
    let tags: [LibraryTagCount]
    let source: String
    let choose: (String) -> Void
    @UIState private var search = ""
    @UIState private var list: TagList?
    private typealias Layout = TagLayout

    var body: some View {
        VStack(spacing: Layout.gap) {
            TextField("查找要合并到的标签", text: $search)
            if let list, list.query == search {
                if list.matching.isEmpty {
                    Text(list.error ?? "找不到其他标签").foregroundStyle(Ink.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Layout.compact) {
                            ForEach(list.matching) { tag in
                                Button {
                                    choose(tag.name)
                                } label: {
                                    HStack {
                                        Text(tag.name).lineLimit(1).help(tag.name)
                                        Spacer()
                                        Text("\(tag.count)").monospacedDigit().foregroundStyle(Ink.secondary)
                                    }.padding(.vertical, Layout.compact).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            } else { ProgressView().controlSize(.small); Spacer() }
        }
        .padding(Layout.inset)
        .frame(width: Layout.pickerWidth, height: Layout.pickerHeight)
        .task(id: search) {
            let query = search
            let rows = await TagList.filter(tags, query: query, excluding: source)
            if !Task.isCancelled, query == search { list = rows }
        }
    }
}

private struct TagDocument: View {
    let doc: Document
    let index: LibraryIndex?

    var body: some View {
        let path = index?.compactPath(to: doc.folderID) ?? ""
        VStack(alignment: .leading, spacing: TagLayout.compact) {
            Text(doc.title).lineLimit(1).help(doc.title)
            Text(path.isEmpty ? "根目录" : path)
                .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1).truncationMode(.middle)
        }
    }
}

private struct TagReview: View {
    let plan: TagPlan
    let library: Library
    let index: LibraryIndex?
    private typealias Layout = TagLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            Text(plan.summary).font(.headline).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("涉及 \(plan.updates.count) 篇文档")
                if plan.overlapping > 0 {
                    Text("其中 \(plan.overlapping) 篇已有目标标签，将去重")
                }
            }.font(.callout).foregroundStyle(Ink.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.gap) {
                    ForEach(library.documents.filter { plan.updates[$0.id] != nil }) { doc in
                        if let result = plan.updates[doc.id] {
                            VStack(alignment: .leading, spacing: Layout.compact) {
                                TagDocument(doc: doc, index: index)
                                let original = doc.tags.joined(separator: LibraryTags.separator)
                                Text("当前　　\(original)").font(.callout).foregroundStyle(Ink.secondary)
                                    .lineLimit(Layout.selectedLines).help(original)
                                let names = result.isEmpty ? "无标签" : result.joined(separator: LibraryTags.separator)
                                Text("修改后　\(names)").font(.callout).foregroundStyle(Ink.accent)
                                    .lineLimit(Layout.selectedLines).help(names)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }.padding(Layout.inset)
    }
}
