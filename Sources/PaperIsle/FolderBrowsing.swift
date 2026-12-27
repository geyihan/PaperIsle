import Foundation
import IsleCore
import OSLog

/// The recursive filter remains the user's search preference. Only the
/// unfiltered home page narrows the catalogue request to its immediate level.
struct FolderBrowseRequest {
    let filter: LibraryFilter
    let state: LocalState
    let layered: Bool

    init(surface: BrowserSurface, scope: Scope, query: String, filter: LibraryFilter, state: LocalState) {
        layered = surface == .home && surface.accepts(scope) && query.clean.isEmpty && filter == LibraryFilter()
        var options = state
        if layered { options.order = state.folderOrder(in: scope) }
        self.state = options
        self.filter = layered ? LibraryFilter(recursive: false) : filter
    }
}

extension LocalState {
    // Older builds validate home only at a library root. Keep the stored
    // surface readable there, with an optional hint for a nested home page.
    var restoredSurface: BrowserSurface {
        if lastFolderHome == true, lastBrowse?.folderID != nil, lastSurface == .directory { return .home }
        return lastSurface ?? .directory
    }

    func shortcutEntries(in shelf: Shelf, folderID: UUID?) -> [Entry] {
        guard let folderID, let shortcuts, !shortcuts.isEmpty else { return [] }
        let documents = Set(shortcuts.lazy.filter { $0.folder == folderID && $0.entry.library == shelf.id }
            .map(\.entry.document))
        guard !documents.isEmpty else { return [] }
        return shelf.library.documents.compactMap { doc in
            guard doc.folderID != folderID, documents.contains(doc.id) else { return nil }
            return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
        }
    }

    mutating func rememberBrowse(_ scope: Scope?, surface: BrowserSurface) {
        lastBrowse = scope
        lastFolderHome = scope?.folderID != nil && surface == .home ? true : nil
        if scope == nil { lastSurface = nil }
        else if lastFolderHome == true { lastSurface = .directory }
        else { lastSurface = surface == .overview ? .home : surface }
    }
}

enum FolderBrowsePolicy {
    static let unavailable = "文件夹已变动，请刷新后重试。"
    static let staleArticle = "文章或所在位置已变动，请重新打开。"
    static let overview = "阅读概览"
    static let up = "返回上一级"
    static let browse = "逐层浏览"
    static let directory = "打开目录与筛选"
    static let folderTitle = "文件夹"
    static let shortcuts = "本机快捷方式"
    static let openShortcut = "打开原文 · 仅本机快捷方式"
    static let removeShortcut = "移除本机快捷方式，保留原文"
    static let pinArticle = "置顶到阅读概览"
    static let articleTitle = "文章"
    static let directTitle = "本层文章"
    static let separator = " · "
    static let missingSummary = "暂无正文"
    static let emptyFolder = "这里还是空的"
    static let emptyLibrary = "知识库里还没有内容"
    static let emptyHint = "新建笔记或文件夹，也可以拖入资料。"
    static let readOnlyHint = "此位置为只读，刷新后可查看新增内容。"
    static let newHere = "在此新建笔记"
    static let newNote = "新建笔记"
    static let newFolder = "新建文件夹"
    static let sort = "文章排序"
    static let layout = "浏览方式"
    static let open = "在此阅读"
    static let edit = "在此直接编辑"
    static let tab = "在标签中打开"
    static let background = "在后台标签中打开"
    static let backgroundHint = "按住 ⌘ 点按，在后台标签中打开"
    static let alreadyOpen = "已在标签中打开"
    static let checkDrafts = "暂时无法核对草稿，请稍后重试。"
    static let chooseDraft = "这篇文章有本机草稿，点开文章后选择「核对草稿」。"
    static let expand = "展开"
    static let collapse = "收起"
    static let enter = "进入文件夹"
    static let openFolder = "打开文件夹"
    static let fileTag = "资料"
    static let hash = "#"
    static let pathSeparator = " / "
    static let noteTag = "笔记"

    static func folderDetail(children: Int, direct: Int) -> String {
        var parts = [String]()
        if children > .zero { parts.append("\(children) 个子文件夹") }
        if direct > .zero { parts.append("\(direct) 篇文章") }
        return parts.isEmpty ? "空文件夹" : parts.joined(separator: separator)
    }

    static func parent(of scope: Scope, in index: LibraryIndex) -> Scope? {
        guard case let .folder(library, id) = scope, let folder = index.byID[id],
              folder.parentID != id, folder.parentID.map({ index.byID[$0] != nil }) != false else { return nil }
        return .place(library, folder.parentID)
    }

    static func current(_ entry: Entry, in shelf: Shelf, scope: Scope) -> Entry? {
        guard scope == .place(shelf.id, entry.doc.folderID), entry.library.id == shelf.id,
              shelf.mode == entry.mode, shelf.library.root == entry.library.root,
              shelf.library.revision == entry.library.revision,
              let doc = shelf.library.documents.first(where: { $0.id == entry.doc.id }),
              doc.folderID == scope.folderID, doc == entry.doc, doc.body.utf8.elementsEqual(entry.doc.body.utf8)
        else { return nil }
        return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
    }
}

extension Workspace {
    var showingOverview: Bool { surface == .overview && scope.folderID == nil && scopedShelf != nil && !hasConditions }

    func searchPath(for entry: Entry) -> String {
        let folders = indexes[entry.library.id]?.path(to: entry.doc.folderID).map(\.name) ?? []
        return ([entry.libraryName] + folders).joined(separator: FolderBrowsePolicy.pathSeparator)
    }

    func showOverview() {
        guard let id = scopedShelf?.id else { return }
        setScope(.library(id), surface: .overview)
    }

    func openParentFolder() {
        guard let index = scopedIndex, let parent = FolderBrowsePolicy.parent(of: scope, in: index) else { return }
        openFolder(parent)
    }

    func openFolderArticle(_ entry: Entry, preview: FolderPreview? = nil, opening: TabOpening = .foreground) {
        guard let live = verifiedFolderArticle(entry, preview: preview) else { return }
        presentFolderArticle(live, opening: opening)
    }

    func readFolderArticle(_ entry: Entry, preview: FolderPreview? = nil) {
        guard let live = verifiedFolderArticle(entry, preview: preview) else { return }
        displayLibraryArticle(live)
    }

    private func verifiedFolderArticle(_ entry: Entry, preview: FolderPreview?) -> Entry? {
        // A preview is validated against its own revision and parent. The
        // parent catalogue may still be loading when its preview is ready.
        guard canSwitchEditor, (!busySearching || preview != nil), panel == nil, browsing, showingHome, activeEditorID == nil,
              let live = folderArticle(entry, preview: preview) else {
            Desktop.log.error("Rejected stale document on folder page")
            notify(FolderBrowsePolicy.staleArticle)
            return nil
        }
        return live
    }

    /// Explicit tab commands, including the writing sidebar, keep their
    /// original editor, draft and background-visit behavior.
    func openVerifiedArticle(_ live: Entry, opening: TabOpening) {
        let existing = editor(for: live.id)
        if opening == .background, existing != nil {
            notify(FolderBrowsePolicy.alreadyOpen)
            return
        }
        let pending = existing.map { tabState.pendingVisits.contains($0.id) } ?? false
        if live.mode.writable { edit(live, opening: opening) }
        else { openReadOnlyTab(live, opening: opening) }
        guard editor(for: live.id) != nil else { return }
        // First activation of a background tab is already handled by tabState.
        if opening == .foreground, !pending, activeEditor?.key == live.id {
            update { $0.recordVisit(live.id) }
        }
        Desktop.log.info("Opened folder article, background: \(opening == .background, privacy: .public), writable: \(live.mode.writable, privacy: .public)")
    }
}
