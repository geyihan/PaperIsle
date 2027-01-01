import SwiftUI
import IsleCore

private enum DraftLayout {
    static let width: CGFloat = 760
    static let height: CGFloat = 504
    static let sidebar: CGFloat = 232
    static let inset: CGFloat = 16
    static let gap: CGFloat = 10
    static let small: CGFloat = 4
    static let lines = 2
    static let untitled = "无标题笔记"
    static let conflict = "原文已变化，或原库和目录暂不可用。可将文字另存为新笔记，保留原文和这份草稿。"
    static let captured = "仅存本机，尚未选择知识库。可复制正文，或另存为新笔记并保留这份草稿。"
    static let approved = "已核准的 MCP 笔记，仅存本机。正文按纯文本展示，另存为新笔记时可选择知识库。"
    static let attachmentWarning = "上次的资料变动只保留了名称，继续编辑时需要核对。"
    static let copyNotice = "另存时保留原草稿，复制正文配图，不复制其他原件和链接绑定。"
}

struct DraftSelection: Sendable {
    let preferred: EntryKey?
    let query: String
    let rows: [DraftRecord]

    init(_ items: [DraftRecord], preferred: EntryKey?, query: String) throws {
        try MarkdownPolicy.field(query)
        let needle = query.clean
        self.preferred = preferred
        self.query = query
        rows = items.filter { draft in
            if let preferred, !draft.existing || draft.documentID != preferred.document || draft.libraryID != preferred.library {
                return false
            }
            return needle.isEmpty || draft.title.localizedCaseInsensitiveContains(needle) ||
                draft.tags.localizedCaseInsensitiveContains(needle) || draft.libraryName.localizedCaseInsensitiveContains(needle) ||
                draft.body.localizedCaseInsensitiveContains(needle)
        }
    }

    func item(_ id: UUID?) -> DraftRecord? { rows.first { $0.id == id } ?? rows.first }
}

private extension DraftRecord {
    var displayTitle: String { title.clean.isEmpty ? DraftLayout.untitled : title.clean }
}

struct DraftCenter: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var preferred: EntryKey?
    @UIState private var selected: UUID?
    @UIState private var removing: DraftRecord?
    @UIState private var query = ""
    @UIState private var filtered: DraftSelection?
    @UIState private var issue = ""
    @UIState private var working = false
    @UIState private var invalidQuery = false

    init(model: Workspace, preferred: EntryKey?) {
        self.model = model
        _preferred = UIState(initialValue: preferred)
    }

    private struct Filter: Equatable {
        let query: String
        let preferred: EntryKey?
        let records: [DraftRecord]
    }
    private var activeFilter: Filter { Filter(query: query, preferred: preferred, records: model.drafts?.items ?? []) }
    private var active: DraftSelection? {
        guard filtered?.query == query, filtered?.preferred == preferred else { return nil }
        return filtered
    }
    private var current: DraftRecord? { active?.item(selected) }
    private var busy: Bool { working || model.inProgress }

    var body: some View {
        VStack(spacing: .zero) {
            header.padding(DraftLayout.inset)
            Divider()
            HStack(spacing: .zero) {
                sidebar.frame(width: DraftLayout.sidebar)
                Divider()
                Group {
                    if model.drafts == nil {
                        BlankState(symbol: "exclamationmark.triangle", title: "草稿箱不可用", detail: DraftPolicy.unavailable.message)
                    } else if invalidQuery {
                        BlankState(symbol: "magnifyingglass", title: "搜索条件无效", detail: "请输入 \(Policy.maxQuery) 字以内的单行关键词。")
                    } else if let current {
                        detail(current).id(current.id)
                    } else if active == nil {
                        ProgressView().controlSize(.small)
                    } else {
                        let none = preferred == nil && query.clean.isEmpty
                        BlankState(symbol: "square.and.pencil", title: none ? "草稿箱为空" : "没有匹配的草稿",
                                   detail: none ? "编辑笔记时自动暂存，保存到知识库后从这里移除。" : "可清除筛选条件或查看其他草稿。")
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer.padding(DraftLayout.inset)
        }.frame(width: DraftLayout.width, height: DraftLayout.height)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task(id: activeFilter) { await filter(activeFilter) }
        .alert("删除这份草稿？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { draft in
            Button("取消", role: .cancel) {}
            Button("删除草稿", role: .destructive) { remove(draft) }
        } message: { draft in
            Text("「\(draft.displayTitle)」将从本机草稿箱永久移除。知识库中的文档与原件保持不变。")
        }
    }

    private var header: some View {
        HStack {
            Text(preferred == nil ? "草稿箱" : "这篇文档有未保存的草稿").font(.title2.weight(.semibold))
            if preferred != nil { Button("所有草稿") { preferred = nil; query = "" } }
            Spacer()
            TextField("搜索标题、正文、标签或库名", text: $query).textFieldStyle(.roundedBorder)
                .frame(width: DraftLayout.sidebar)
        }
    }

    private var sidebar: some View {
        List(selection: $selected) {
            ForEach(active?.rows ?? []) { item in
                VStack(alignment: .leading, spacing: DraftLayout.small) {
                    Text(item.displayTitle).lineLimit(1).help(item.displayTitle)
                    Text(item.libraryName + (item.existing ? " · 编辑" : " · 新建"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Text(item.updated, format: .dateTime.month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, DraftLayout.small).tag(item.id)
            }
        }.listStyle(.sidebar)
    }

    private func detail(_ item: DraftRecord) -> some View {
        let captured = QuickCaptureStore.isDetached(item)
        let approved = MCPNoteDraft.isApproved(item)
        let live = captured ? nil : model.shelves.first { $0.id == item.libraryID }
        let matches = live.map { $0.mode.writable && item.matches($0.library) } ?? false
        return VStack(alignment: .leading, spacing: DraftLayout.gap) {
            Text(item.displayTitle).font(.title3.weight(.semibold)).lineLimit(DraftLayout.lines)
                .textSelection(.enabled).help(item.displayTitle)
            if matches, let live {
                let path = live.displayName + " / " + live.library.folderPath(item.folderID)
                Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path)
            } else {
                Text(approved ? DraftLayout.approved : (captured ? DraftLayout.captured : DraftLayout.conflict))
                    .foregroundStyle(Ink.accent).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !item.tags.isEmpty || !item.attributes.isEmpty {
                Text("标签　\(item.tags)　·　\(item.attributes.count) 项属性")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).help(item.tags)
            }
            if !item.fileNames.isEmpty || !item.removedNames.isEmpty {
                Text(DraftLayout.attachmentWarning).font(.callout).foregroundStyle(Ink.accent)
            }
            Divider()
            if approved {
                ScrollView {
                    Text(verbatim: item.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                WritingPreview(text: item.body, live: false, theme: model.appearance.documentTheme, serif: model.serif)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("复制正文") { FilePanels.copy(item.body) }.disabled(item.body.isEmpty)
                Spacer()
                Menu("另存为新笔记") {
                    ForEach(model.writable) { shelf in
                        Button("在「\(shelf.displayName)」中新建…") { resume(item, copyID: shelf.id) }
                    }
                }.fixedSize().disabled(model.writable.isEmpty).help(DraftLayout.copyNotice)
                if !captured { Button("继续编辑") { resume(item) }.themedPrimary().disabled(!matches) }
            }
        }.padding(DraftLayout.inset)
    }

    private var footer: some View {
        HStack {
            if let current {
                Button("删除草稿…", role: .destructive) { removing = current }
            }
            if !issue.isEmpty {
                Text(issue).foregroundStyle(Ink.accent).lineLimit(DraftLayout.lines).help(issue)
            } else {
                Text("仅存本机 · 正式保存后清除对应草稿").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let preferred, let shelf = model.writable.first(where: { $0.id == preferred.library }),
               let document = shelf.library.documents.first(where: { $0.id == preferred.document }) {
                Button("编辑已保存版本") { model.openEditor(shelf.library, document, []) }
                    .help("保留现有草稿，从知识库中的版本重新编辑")
            }
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @MainActor private func filter(_ input: Filter) async {
        invalidQuery = false
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try DraftSelection(input.records, preferred: input.preferred, query: input.query)
            }.value
            guard !Task.isCancelled, input == activeFilter else { return }
            filtered = result
            selected = result.item(selected)?.id
        } catch {
            guard !Task.isCancelled, input == activeFilter else { return }
            invalidQuery = true
            filtered = nil
        }
    }

    private func resume(_ item: DraftRecord, copyID: UUID? = nil) {
        guard !busy else { return }
        working = true
        Task {
            defer { working = false }
            do { try await model.continueDraft(item, asCopyIn: copyID) }
            catch { issue = error.localizedDescription }
        }
    }

    private func remove(_ item: DraftRecord) {
        working = true
        Task {
            defer { working = false }
            do {
                guard !model.editorTabs.contains(where: { $0.id == item.id }) else { throw TabPolicy.inUse }
                try await model.replaceDraft(item, with: nil)
                issue = ""
                filtered = nil
                if let preferred, model.drafts?.items.contains(where: {
                    $0.libraryID == preferred.library && $0.documentID == preferred.document
                }) == false { self.preferred = nil }
            } catch { issue = error.localizedDescription }
        }
    }
}
