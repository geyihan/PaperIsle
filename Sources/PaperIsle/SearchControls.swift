import SwiftUI
import IsleCore

private enum SearchLayout {
    static let gap: CGFloat = 12
    static let inset: CGFloat = 22
    static let labelWidth: CGFloat = 65
    static let hintLines = 2
    static let summaryLines = 4
    static let dateHint = "YYYY-MM-DD"
    static let divider = " · "
}

struct SearchCriteria: Equatable {
    var keywords = ""
    var phrase = ""
    var excluded = ""
    var folder = ""
    var author = ""
    var start = ""
    var end = ""
    var tag = ""
    var kind: LibraryKind = .all
    var recursive = true

    func build(scope: Scope) throws -> (query: String, filter: LibraryFilter) {
        let inputs = [keywords, phrase, excluded, folder, author, start, end, tag]
        guard inputs.allSatisfy({ $0.utf8.count <= ReadingPolicy.maxQueryBytes &&
            $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw Problem("搜索字段包含控制字符或长度超限。")
        }
        var tokens = keywords.clean.isEmpty ? [String]() : [keywords]
        func append(_ value: String, field: AdvancedQuery.Field? = nil, excluded: Bool = false) {
            guard !value.clean.isEmpty else { return }
            let prefix = field.map { $0.rawValue + ":" } ?? ""
            tokens.append((excluded ? "-" : "") + prefix + AdvancedQuery.quoted(value.clean))
        }
        append(phrase)
        append(excluded, excluded: true)
        append(folder, field: .folder)
        append(author, field: .author)
        append(start, field: .after)
        append(end, field: .before)
        let raw = tokens.joined(separator: " ")
        let parsed = try AdvancedQuery(raw)
        let validatedTag = tag.clean.isEmpty ? nil : try Organization.tags([tag]).first
        let filter = LibraryFilter(kind: kind, tag: validatedTag, recursive: scope.libraryID == nil || recursive)
        guard !parsed.isEmpty || filter != LibraryFilter() else { throw Problem("请至少填写一项搜索条件。") }
        guard scope.folderID == nil || kind != .root else { throw Problem("未归档文档位于库根目录，需调整搜索范围。") }
        return (raw.clean, filter)
    }
}

struct SearchSheet: View {
    private enum Hint {
        static let keywords = "多个词以空格分隔，支持 tag:阅读、type:pdf 等条件"
        static let folder = "名称或路径，如 读书笔记/随笔，包含下级文件夹"
    }
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: SearchCriteria
    @UIState private var scope: Scope
    @UIState private var issue = ""

    init(model: Workspace) {
        self.model = model
        _draft = UIState(initialValue: SearchCriteria(keywords: model.query, tag: model.filters.tag ?? "",
                                                      kind: model.filters.kind, recursive: model.filters.recursive))
        _scope = UIState(initialValue: model.scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SearchLayout.gap) {
            Text("高级搜索").font(.title2.weight(.semibold))
            row("范围") {
                Picker("搜索范围", selection: $scope) {
                    if model.scope != .all && model.scope != .saved && (model.scope.folderID != nil || model.scope.libraryID == nil) {
                        Text("当前 · " + model.scopeTitle).tag(model.scope)
                    }
                    Text("全部知识库").tag(Scope.all)
                    Text("我的收藏").tag(Scope.saved)
                    ForEach(model.shelves) { shelf in Text(shelf.displayName).tag(Scope.library(shelf.id)) }
                }.labelsHidden()
                if scope.libraryID != nil {
                    Toggle("包含子目录", isOn: $draft.recursive).toggleStyle(.checkbox).fixedSize()
                }
            }
            row("关键词") { TextField(Hint.keywords, text: $draft.keywords) }
            row("完整短语") { TextField("按连续文字匹配", text: $draft.phrase) }
            row("排除短语") { TextField("不包含这些连续文字", text: $draft.excluded) }
            Divider()
            row("文件夹") { TextField(Hint.folder, text: $draft.folder) }
            row("标签") {
                TextField("完整标签名", text: $draft.tag)
                Text("作者").foregroundStyle(.secondary)
                TextField("作者属性值", text: $draft.author)
            }
            row("类型") {
                Picker("类型", selection: $draft.kind) {
                    ForEach(LibraryKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
            }
            row("更新时间") {
                TextField("起始日期", text: $draft.start, prompt: Text(SearchLayout.dateHint))
                Text("至").foregroundStyle(.secondary)
                TextField("截止日期", text: $draft.end, prompt: Text(SearchLayout.dateHint))
                Text("不含截止日").font(.callout).foregroundStyle(.secondary)
            }
            Text(issue.isEmpty ? "所有条件同时生效。日期按本地时间计算，搜索语句最多 \(Policy.maxQuery) 个字符。" : issue)
                .foregroundStyle(issue.isEmpty ? Ink.secondary : Ink.accent)
                .font(.callout).lineLimit(SearchLayout.hintLines).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("清除条件") { draft = SearchCriteria(); issue = "" }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("搜索") {
                    do {
                        let result = try draft.build(scope: scope)
                        try model.applySearch(result.query, in: scope, filter: result.filter)
                    } catch { issue = error.localizedDescription }
                }.mistPrimaryAction().keyboardShortcut(.defaultAction)
            }
        }.padding(SearchLayout.inset).frame(width: Desktop.sheetWidth).mistSheet()
    }

    private func row<Fields: View>(_ title: String, @ViewBuilder fields: () -> Fields) -> some View {
        HStack(spacing: SearchLayout.gap) {
            Text(title).foregroundStyle(.secondary).frame(width: SearchLayout.labelWidth, alignment: .trailing)
            fields()
        }
    }
}

private extension SavedSearch {
    func summary(scopeName: String) -> String {
        [scopeName, query, filter.tag.map { "#" + $0 } ?? "", filter.kind == .all ? "" : filter.kind.rawValue,
         filter.recursive ? "" : "仅本级"].filter { !$0.isEmpty }.joined(separator: SearchLayout.divider)
    }
}

struct SaveSearchSheet: View {
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var name = ""
    @UIState private var issue = ""
    var body: some View {
        let item = SavedSearch(name: name, scope: model.scope, query: model.query, filter: model.filters)
        VStack(alignment: .leading, spacing: SearchLayout.gap) {
            Text("保存搜索").font(.title2.weight(.semibold))
            Text(item.summary(scopeName: model.scopeTitle)).lineLimit(SearchLayout.summaryLines).foregroundStyle(.secondary)
            TextField("搜索名称", text: $name)
            Text(issue.isEmpty ? "条件和范围仅存于本机。再次打开时显示当时符合条件的文档。" : issue)
                .font(.callout).foregroundStyle(issue.isEmpty ? Ink.secondary : Ink.accent)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try model.saveSearch(named: name) }
                    catch { issue = error.localizedDescription }
                }.mistPrimaryAction().keyboardShortcut(.defaultAction)
            }
        }.padding(SearchLayout.inset).frame(width: Desktop.sheetWidth).mistSheet()
    }
}

struct SavedSearchRow: View {
    @ObservedObject var model: Workspace
    let item: SavedSearch
    private var title: String {
        switch item.scope {
        case .all: return "全部知识库"
        case .saved: return "我的收藏"
        case .smart(let id): return model.local.rules?.first { $0.id == id }?.name ?? "智能文件夹不可用"
        case .folder(let library, let id):
            guard let index = model.indexes[library], index.byID[id] != nil else { return "目录不可用" }
            return index.compactPath(to: id)
        case .library(let id): return model.shelves.first { $0.id == id }?.displayName ?? "知识库未连接"
        }
    }
    var body: some View {
        let active = item.scope == model.scope && item.query == model.query.clean && item.filter == model.filters
        Button { model.runSaved(item) } label: {
            SidebarLabel(title: item.name, symbol: "magnifyingglass", active: active)
                .foregroundStyle(active ? Ink.accent : Ink.primary)
        }.buttonStyle(.plain).help(item.summary(scopeName: title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .contextMenu {
                Button("运行搜索") { model.runSaved(item) }
                Button("删除已存搜索", role: .destructive) { model.removeSearch(item.id) }
            }
    }
}

struct SearchPreview: View {
    let hit: SearchHit?
    let library: String?
    let fallback: String
    var preview: AttributedString {
        guard let hit, !hit.snippet.isEmpty else { return AttributedString(fallback) }
        let prefix = [library ?? "", hit.location].filter { !$0.isEmpty }.joined(separator: SearchLayout.divider)
        var result = AttributedString(hit.snippet)
        if !hit.term.isEmpty, let range = result.range(of: hit.term, options: .caseInsensitive) {
            result[range].swiftUI.foregroundColor = Ink.accent
            result[range].foundation.inlinePresentationIntent = .stronglyEmphasized
        }
        return prefix.isEmpty ? result : AttributedString(prefix + SearchLayout.divider) + result
    }
    var body: some View {
        let content = preview
        Text(content).help(String(content.characters))
    }
}

struct DocumentPinButton: View {
    @ObservedObject var model: Workspace
    let key: EntryKey
    var body: some View {
        let pinned = model.pinnedDocuments.contains(key)
        Button { model.toggleDocumentPin(key) } label: {
            Label(pinned ? "取消文档置顶" : FolderBrowsePolicy.pinArticle, systemImage: pinned ? "pin.slash" : "pin")
        }
    }
}
