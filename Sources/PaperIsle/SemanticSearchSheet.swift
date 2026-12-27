import SwiftUI
import IsleCore

enum SemanticUI {
    static let similar = "查找相似文档…", similarTitle = "相似文档", open = "回到原文"
    static let missing = "文档不可用", repeatSearch = "重新查找"
    static let command = "本机语义检索…", title = "本机语义检索", prompt = "输入一句话查找相关文档"
    static let search = "检索", close = "关闭", cancel = "停止", busy = "正在本机检索…"
    static let privacy = "在当前条件下检索标题和正文片段。输入仅在本次面板中使用。"
    static let empty = "当前范围没有匹配的文档。", fallback = "部分内容仅用文字匹配"
    static let clipped = "部分正文仅取开头片段", recent = "最近访问", direct = "仅本级"
    static let literal = "原文命中", related = "语义相似", overlap = "文字重合"
    static let separator = " · ", symbol = "text.magnifyingglass"
    static let width: CGFloat = 656, height: CGFloat = 490, minimumWidth: CGFloat = 450
    static let minimumHeight: CGFloat = 380, gap: CGFloat = 12, small: CGFloat = 6, inset: CGFloat = 20
    static let lines = 2, excerptLines = 4

    static func method(_ method: SemanticResults.Method) -> String {
        switch method {
        case .literal: literal
        case .semantic: related
        case .overlap: overlap
        }
    }

    @MainActor static func scopeText(_ model: Workspace) -> String {
        var details = [model.surface == .recent ? SemanticUI.recent : model.scopeTitle]
        if model.surface == .recent, let selected = model.recentLibraryID,
           let library = model.shelves.first(where: { $0.id == selected }) {
            details.append(library.displayName)
        }
        if case .folder = model.scope, let shelf = model.scopedShelf { details.insert(shelf.displayName, at: 0) }
        if !model.query.isEmpty { details.append(model.query) }
        if let tag = model.filters.tag { details.append("#" + tag) }
        if model.filters.kind != .all { details.append(model.filters.kind.rawValue) }
        if !model.filters.recursive || model.showingHome { details.append(SemanticUI.direct) }
        return details.joined(separator: SemanticUI.separator)
    }

    static func summary(_ result: SemanticResults) -> String {
        var parts = ["已检索 \(result.inspected) 篇"]
        if result.omitted > 0 { parts.append("另有 \(result.omitted) 篇未参与") }
        if result.truncated { parts.append(clipped) }
        if result.limitedResults { parts.append("只显示前 \(SemanticPolicy.maxResults) 篇") }
        if result.usedFallback { parts.append(fallback) }
        return parts.joined(separator: separator)
    }
}

@MainActor
struct SemanticSearchSheet: View {
    private typealias UI = SemanticUI
    @ObservedObject var model: Workspace
    let seed: EntryKey?
    @UIState private var session: SemanticPanelSession
    @UIState private var query = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: Workspace, seed: EntryKey? = nil, session: SemanticPanelSession? = nil) {
        self.seed = seed
        self.model = model
        _session = UIState(initialValue: session ?? SemanticPanelSession())
    }

    private var intent: SemanticIntent? {
        if let seed { return SemanticIntent(similarTo: seed) }
        return try? SemanticIntent(query: query)
    }
    private var ready: Bool { SemanticScopeStamp.ready(model) }

    var body: some View {
        let scope = SemanticScopeStamp(model)
        let scopeText = UI.scopeText(model)
        VStack(alignment: .leading, spacing: UI.gap) {
            Label(seed == nil ? UI.title : UI.similarTitle, systemImage: UI.symbol).font(.title2.bold())
            Text(verbatim: scopeText).lineLimit(UI.lines).help(scopeText)
            HStack {
                if let seed {
                    Text(verbatim: model.materialEntry(seed)?.doc.title ?? UI.missing)
                        .font(.headline).lineLimit(UI.lines)
                    Spacer()
                } else {
                    TextField(UI.prompt, text: Binding(get: { query }, set: { input in
                        session.clear()
                        query = input
                    }))
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { submit() }
                }
                if session.busy {
                    Button(UI.cancel) { session.clear() }
                } else {
                    Button(seed == nil ? UI.search : UI.repeatSearch) { submit() }.disabled(intent == nil || !ready)
                }
            }
            Divider()
            content(scope)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(UI.close) { session.clear(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(UI.inset)
        .frame(minWidth: UI.minimumWidth, idealWidth: UI.width, minHeight: UI.minimumHeight, idealHeight: UI.height)
        .onAppear {
            if seed == nil { focused = true }
            else if session.result == nil { submit() }
        }
        .onChange(of: scope) { _, next in session.invalidateIfNeeded(next) }
        .onDisappear { session.clear() }
    }

    private func submit() {
        guard ready, !session.busy, let intent else { return }
        session.start(model, intent: intent)
    }

    @ViewBuilder private func content(_ scope: SemanticScopeStamp) -> some View {
        if !ready {
            Text(SemanticPanelSession.unavailable).foregroundStyle(.secondary)
        } else if !query.isEmpty && intent == nil {
            Text(SemanticPolicy.invalidQuery.message).foregroundStyle(.red)
        } else if let issue = session.issue {
            Text(verbatim: issue).foregroundStyle(.red)
        } else if session.busy {
            ProgressView(UI.busy).controlSize(.small)
        } else if let result = session.result, scope == session.stamp {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.gap) {
                    Text(verbatim: UI.summary(result)).foregroundStyle(.secondary).font(.callout)
                    if result.hits.isEmpty { Text(UI.empty) }
                    ForEach(result.hits) { hit in
                        Divider()
                        row(hit)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(seed == nil ? UI.prompt : UI.repeatSearch).foregroundStyle(.secondary)
        }
    }

    private func row(_ hit: SemanticResults.Hit) -> some View {
        VStack(alignment: .leading, spacing: UI.small) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: hit.source.title).font(.headline).lineLimit(UI.lines)
                Spacer()
                Text(UI.method(hit.method)).foregroundStyle(.secondary).fixedSize()
                Button(UI.open) { session.open(hit.id, in: model) }
                    .accessibilityLabel(UI.open + UI.separator + hit.source.title)
            }
            if let library = model.shelves.first(where: { $0.id == hit.id.library }) {
                Text(verbatim: library.displayName).font(.caption).foregroundStyle(.secondary)
            }
            if case .body = hit.excerpt.origin {
                Text(verbatim: hit.excerpt.text).lineLimit(UI.excerptLines).textSelection(.enabled)
            }
        }
    }
}
