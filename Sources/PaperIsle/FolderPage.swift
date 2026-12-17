import SwiftUI
import IsleCore
import OSLog

enum FolderPageLayout {
    static let edge = BrowserLayout.inset
    static let gap: CGFloat = 14
    static let inline: CGFloat = 8
    static let small: CGFloat = 5
    static let sectionGap: CGFloat = 28
    static let headerTop: CGFloat = 26
    static let inset: CGFloat = 17
    static let corner: CGFloat = 12
    static let title: CGFloat = 26
    static let heading: CGFloat = 16
    static let name: CGFloat = 15
    static let summary: CGFloat = 13
    static let secondary: CGFloat = 12
    static let summaryLines = 2
    static let summarySpacing: CGFloat = 4
    static let rule: CGFloat = 1
    static let selectedRule: CGFloat = 1.5
    static let tileHeight: CGFloat = 88
    static let articleHeight: CGFloat = 157
    static let listHeight: CGFloat = 54
    static let folderWidth: CGFloat = 214
    static let articleWidth: CGFloat = 269
    static let folderColumns = 4
    static let articleColumns = 3
    static let single = 1
    static let midpoint: CGFloat = 0.5
    static let tagPriority = 1.0
    static let listTagWidth: CGFloat = 164
    static let maxLabels = 2
    static let tagCorner: CGFloat = 5
    static let tagPadding: CGFloat = 3
    static let shadow: CGFloat = 0.035
    static let blur: CGFloat = 4
    static let drop: CGFloat = 2
    static let cardIcon = "square.grid.2x2"
    static let listIcon = "list.bullet"
    static let backIcon = "chevron.left"
    static let expandIcon = "chevron.down"
    static let collapseIcon = "chevron.up"
    static let nextIcon = "chevron.right"
    static let sortIcon = "arrow.up.arrow.down"
    static let openedIcon = "rectangle.on.rectangle"
    static let articleIcon = "doc.text"
    static let shortcutIcon = "arrow.turn.up.right"
    static let removeIcon = "xmark"
    static let openIcon = "arrow.up.right"
    static let bookmark = "bookmark.fill"
    static let pin = "pin.fill"
    static let menuIcon = "ellipsis"
    static let folderIcon = "folder.fill"
    static let newNoteIcon = "square.and.pencil"
    static let addIcon = "folder.badge.plus"
    static let actionSize: CGFloat = 30

    // Lower bound for the content height, excluding headings and padding.
    static func gridHeight(width: CGFloat, count: Int, folders: Bool, mode: FolderViewMode) -> CGFloat {
        guard count > .zero else { return .zero }
        let columns = columns(width: width, count: count, folders: folders, mode: mode)
        let gaps = (count - single) / columns
        let height = mode == .list ? listHeight : (folders ? tileHeight : articleHeight)
        return CGFloat(gaps + single) * height + CGFloat(gaps) * (mode == .cards ? gap : .zero)
    }

    static func columns(width: CGFloat, count: Int, folders: Bool, mode: FolderViewMode) -> Int {
        guard mode == .cards, width.isFinite, width > .zero, count > .zero else { return single }
        let minimum = folders ? folderWidth : articleWidth
        let limit = min(count, folders ? folderColumns : articleColumns)
        let fitting = (width + gap) / (minimum + gap)
        return Int(max(CGFloat(single), min(CGFloat(limit), fitting)))
    }
}

struct FolderPage: View {
    private typealias Layout = FolderPageLayout
    private typealias Labels = FolderBrowsePolicy
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let index: LibraryIndex
    // A disappearing page can receive a final workspace update for the next
    // scope. Keep this instance bound to the same identity as its .id.
    let scope: Scope
    @UIState private var selection: FolderBatchSelection?
    @UIState private var loadedPreview: FolderPreview?
    @UIState private var previewArticles = [Entry]()
    private var mode: FolderViewMode { model.folderView(in: scope) }
    private var folders: [LibraryFolder] { index.branches[scope.folderID] ?? [] }
    private var profile: FolderProfile? { scope.folderID.flatMap { index.byID[$0]?.profile } }
    private var summary: String {
        [profile?.owner, profile?.summary].compactMap { $0?.clean }.filter { !$0.isEmpty }
            .joined(separator: Labels.separator)
    }

    var body: some View {
        let preview = model.folderPreview
        VStack(alignment: .leading, spacing: .zero) {
            header
                .padding(.horizontal, Layout.edge)
                .padding(.top, Layout.headerTop)
                .padding(.bottom, Layout.edge)
            GeometryReader { pane in
                let width = pane.size.width - Layout.edge - Layout.edge
                ScrollViewReader { reader in
                    browser(width: width, preview: preview)
                        .onChange(of: preview?.folderID) { previous, selected in
                            // Removing an earlier panel can lift the newly tapped
                            // folder above the viewport. Scroll only as far as needed.
                            guard let previous, let selected,
                                  let old = folders.firstIndex(where: { $0.id == previous }),
                                  let new = folders.firstIndex(where: { $0.id == selected }) else { return }
                            let columns = Layout.columns(width: width, count: folders.count, folders: true, mode: mode)
                            if new / columns > old / columns { reader.scrollTo(selected) }
                        }
                }
            }
        }
        .buttonStyle(.plain)
        .onChange(of: selectionPage) { _, _ in selection = nil }
        .onChange(of: preview) { _, next in selection?.changePreview(next) }
        .task(id: preview) {
            guard let preview else {
                loadedPreview = nil
                previewArticles = []
                return
            }
            guard loadedPreview != preview else { return }
            let job = Task.detached(priority: .userInitiated) { [shelf, index] in
                preview.articles(in: shelf, index: index)
            }
            let rows = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, preview == model.folderPreview else { return }
            previewArticles = rows
            loadedPreview = preview
        }
    }

    private func browser(width: CGFloat, preview: FolderPreview?) -> some View {
        let articles = model.folderArticles
        let shortcuts = model.local.shortcutEntries(in: shelf, folderID: scope.folderID)
        return ScrollView {
            // Only three sections. Measure their real heights when a large
            // preview is replaced, while keeping the rows inside each grid lazy.
            VStack(alignment: .leading, spacing: Layout.sectionGap) {
                if !folders.isEmpty {
                    VStack(alignment: .leading, spacing: Layout.gap) {
                        heading(Labels.folderTitle, count: folders.count)
                        folderRows(width: width, preview: preview)
                    }
                }
                if !articles.isEmpty {
                    VStack(alignment: .leading, spacing: Layout.gap) {
                        heading(folders.isEmpty ? Labels.articleTitle : Labels.directTitle, count: articles.count)
                        LazyVGrid(columns: grid(width, count: articles.count, folders: false), spacing: spacing) {
                            ForEach(articles) { entry in
                                article(entry)
                            }
                        }
                    }
                } else if model.busySearching {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                } else if folders.isEmpty && shortcuts.isEmpty {
                    empty
                }
                if let id = scope.folderID, !shortcuts.isEmpty {
                    VStack(alignment: .leading, spacing: Layout.gap) {
                        heading(Labels.shortcuts, count: shortcuts.count)
                        FolderShortcutRows(model: model, folderID: id, links: shortcuts)
                    }
                }
            }
            .padding(.horizontal, Layout.edge)
            // The first article opens the tab strip above this view.
            // Leave enough room for the final row at the same offset.
            .padding(.bottom, max(Layout.sectionGap, EditorTabBar.height))
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(FolderScrollProbe(memory: model.folderScrollMemory, shelf: shelf, scope: scope,
                                          mode: mode, ready: !model.busySearching && (preview == nil || preview == loadedPreview),
                                          minimumHeight: gridHeight(width, articles: articles.count, preview: preview)))
        }
    }

    private func gridHeight(_ width: CGFloat, articles: Int, preview: FolderPreview?) -> CGFloat {
        let base = Layout.gridHeight(width: width, count: articles, folders: false, mode: mode)
            + Layout.gridHeight(width: width, count: folders.count, folders: true, mode: mode)
        guard let preview, loadedPreview == preview else { return base }
        let inner = width - Layout.gap - Layout.gap
        let children = index.branches[preview.folderID]?.count ?? .zero
        return base + Layout.gridHeight(width: inner, count: children, folders: true, mode: mode)
            + Layout.gridHeight(width: inner, count: previewArticles.count, folders: false, mode: mode)
    }

    @ViewBuilder
    private func folderRows(width: CGFloat, preview: FolderPreview?) -> some View {
        let columns = grid(width, count: folders.count, folders: true)
        if let preview, let slot = folders.firstIndex(where: { $0.id == preview.folderID }) {
            // Keep both grids the original width, even when the last row is incomplete.
            let end = min(folders.count, (slot / columns.count + Layout.single) * columns.count)
            folderGrid(folders.prefix(end), columns: columns, selected: preview.folderID)
            previewPanel(preview, folder: folders[slot], width: width)
            if end < folders.count {
                folderGrid(folders.dropFirst(end), columns: columns, selected: nil)
            }
        } else {
            folderGrid(folders[...], columns: columns, selected: nil)
        }
    }

    private func folderGrid(_ items: ArraySlice<LibraryFolder>, columns: [GridItem], selected: UUID?) -> some View {
        LazyVGrid(columns: columns, spacing: spacing) {
            ForEach(items) { folder in
                FolderTile(model: model, shelf: shelf, folder: folder, mode: mode,
                           children: index.branches[folder.id]?.count ?? .zero,
                           count: index.directCounts[folder.id] ?? .zero, expanded: folder.id == selected) {
                    model.toggleFolderPreview(folder.id, in: scope, shelf: shelf)
                }
            }
        }
    }

    private func previewPanel(_ preview: FolderPreview, folder: LibraryFolder, width: CGFloat) -> some View {
        let children = index.branches[folder.id] ?? []
        let shortcuts = model.local.shortcutEntries(in: shelf, folderID: folder.id)
        let inner = width - Layout.gap - Layout.gap
        let shape = RoundedRectangle(cornerRadius: Layout.corner, style: .continuous)
        let icon = model.browserIcon(in: shelf, folder: folder, defaultFolder: Layout.folderIcon)
        return VStack(alignment: .leading, spacing: Layout.gap) {
            HStack(spacing: Layout.inline) {
                BrowserPlaceIcon(display: icon, showDefault: true)
                Text(verbatim: folder.name).font(.headline).lineLimit(Layout.single).truncationMode(.middle)
                Spacer(minLength: .zero)
                if shelf.mode.writable {
                    Button { model.newDocument(in: preview) } label: {
                        Label(Labels.newHere, systemImage: Layout.newNoteIcon)
                            .font(.callout).foregroundStyle(Ink.accent).fixedSize()
                    }
                    .help([Labels.newHere, folder.name].joined(separator: Labels.separator))
                    .disabled(!model.canSwitchEditor)
                    Divider().frame(height: Layout.name)
                }
                Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
                    HStack(spacing: Layout.small) {
                        Text(Labels.enter)
                        Image(systemName: Layout.openIcon)
                    }
                    .font(.callout).foregroundStyle(Ink.accent).fixedSize()
                }
            }
            if !children.isEmpty {
                LazyVGrid(columns: grid(inner, count: children.count, folders: true), spacing: spacing) {
                    ForEach(children) { child in
                        FolderTile(model: model, shelf: shelf, folder: child, mode: mode,
                                   children: index.branches[child.id]?.count ?? .zero,
                                   count: index.directCounts[child.id] ?? .zero)
                    }
                }
            }
            if preview != loadedPreview {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if !previewArticles.isEmpty {
                LazyVGrid(columns: grid(inner, count: previewArticles.count, folders: false), spacing: spacing) {
                    ForEach(previewArticles) { entry in
                        article(entry, preview: preview)
                    }
                }
            } else if children.isEmpty && shortcuts.isEmpty {
                Text(Labels.emptyFolder).foregroundStyle(Ink.secondary)
            }
            if !shortcuts.isEmpty {
                heading(Labels.shortcuts, count: shortcuts.count)
                FolderShortcutRows(model: model, folderID: folder.id, links: shortcuts)
            }
        }
        .padding(Layout.gap)
        .background(Ink.wash, in: shape)
        .overlay { shape.strokeBorder(Ink.edge, lineWidth: Layout.rule) }
    }

    private var spacing: CGFloat { mode == .cards ? Layout.gap : .zero }

    private func grid(_ width: CGFloat, count: Int, folders: Bool) -> [GridItem] {
        let number = Layout.columns(width: width, count: count, folders: folders, mode: mode)
        return Array(repeating: GridItem(.flexible(), spacing: Layout.gap), count: number)
    }

    private func heading(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Layout.inline) {
            Text(title).font(.system(size: Layout.heading, weight: .semibold))
            Text(count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Layout.inline) {
            HStack(spacing: Layout.inline) {
                let folder = scope.folderID.flatMap { index.byID[$0] }
                BrowserPlaceIcon(display: model.browserIcon(in: shelf, folder: folder))
                    .font(.system(size: Layout.title))
                Text(verbatim: model.scopeTitle).font(.system(size: Layout.title, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(model.scopeTitle)
                Text(shelf.mode.label).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
                Spacer(minLength: .zero)
                controls
            }
            if let selection {
                FolderBatchBar(selection: selection, total: articleCount, ready: selectionReady,
                               selectAll: selectAll, perform: perform) { self.selection = nil }
                    .disabled(model.inProgress || model.activeEditorID != nil)
            } else if scope == .library(shelf.id) {
                LibraryHomeShortcuts(model: model, shelf: shelf, index: index)
            } else if !summary.isEmpty {
                Text(verbatim: summary).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(Layout.summaryLines).help(summary)
            }
        }
    }

    private var controls: some View {
        return HStack(spacing: Layout.inline) {
            if selection == nil && articleCount > .zero {
                Button(action: beginSelection) {
                    Label(FolderBatchUI.start, systemImage: FolderBatchUI.startIcon)
                        .foregroundStyle(Ink.accent)
                }.help(FolderBatchUI.startHint).disabled(!selectionReady)
            }
            if scope == .library(shelf.id) {
                LibraryHomeSettingsButton(model: model, shelf: shelf)
            }
            if shelf.mode.writable {
                IconButton(Layout.addIcon, Labels.newFolder) { model.startFolder() }
            }
            Menu {
                Picker(Labels.sort, selection: Binding(
                    get: { model.folderOrder(in: scope) },
                    set: { model.setFolderOrder($0, in: scope) }
                )) {
                    ForEach(LibraryOrder.allCases, id: \.self) { order in Text(order.rawValue).tag(order) }
                }.pickerStyle(.inline)
            } label: {
                Image(systemName: Layout.sortIcon).frame(width: Layout.actionSize, height: Layout.actionSize)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(Labels.sort).help(Labels.sort + Labels.separator + model.folderOrder(in: scope).rawValue)
            Picker(Labels.layout, selection: Binding(
                get: { model.folderView(in: scope) },
                set: { model.setFolderView($0, in: scope) }
            )) {
                ForEach(FolderViewMode.allCases) { item in
                    Image(systemName: item == .cards ? Layout.cardIcon : Layout.listIcon)
                        .accessibilityLabel(item.title).help(item.title).tag(item)
                }
            }.pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel(Labels.layout)
            Menu {
                Button(Labels.directory) { model.showContents() }
                Button(Labels.overview) { model.showOverview() }
                if shelf.mode == .readOnly && scope.folderID != nil {
                    Button("订阅更新…") { model.panel = .subscription(shelf) }
                }
                Divider()
                FolderActions(model: model, shelf: shelf, folderID: scope.folderID)
                if shelf.mode.writable {
                    Divider()
                    Button("管理发布…") { model.panel = .publications }
                }
            } label: {
                Image(systemName: Layout.menuIcon).frame(width: Layout.actionSize, height: Layout.actionSize)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(menuHint).help(menuHint)
        }.fixedSize().disabled(model.inProgress)
    }

    private var menuHint: String {
        scope.folderID == nil ? BrowserPageLayout.menuHint : BrowserPageLayout.folderHint
    }

    private var empty: some View {
        VStack(spacing: Layout.inset) {
            BlankState(symbol: Layout.folderIcon,
                       title: scope.folderID == nil ? Labels.emptyLibrary : Labels.emptyFolder,
                       detail: shelf.mode.writable ? Labels.emptyHint : Labels.readOnlyHint)
            if shelf.mode.writable {
                HStack(spacing: Layout.gap) {
                    Button(Labels.newFolder) { model.startFolder() }.paperAction(primary: false)
                    Button(Labels.newNote) { model.newDocument() }.paperAction()
                }.disabled(model.inProgress)
            }
        }.frame(maxWidth: .infinity).padding(.top, BrowserLayout.emptyTop)
    }
}

private extension FolderPage {
    var selectionPage: FolderBatchSelection.Page? {
        FolderBatchSelection.Page(shelf: shelf, index: index, scope: scope)
    }

    var expandedRows: [Entry] {
        guard let loadedPreview, loadedPreview == model.folderPreview else { return [] }
        return previewArticles
    }

    var articleCount: Int { model.folderArticles.count + expandedRows.count }

    var selectionReady: Bool {
        guard model.browsing, model.showingHome, model.scope == scope,
              !model.busySearching, !model.inProgress, model.panel == nil, model.activeEditorID == nil,
              let live = model.scopedShelf, let liveIndex = model.scopedIndex, let page = selectionPage,
              page == FolderBatchSelection.Page(shelf: live, index: liveIndex, scope: model.scope)
        else { return false }
        let preview = model.folderPreview
        guard preview == nil || preview == loadedPreview else { return false }
        if let selection { return selection.page == page && selection.preview == preview }
        return true
    }

    func beginSelection() {
        guard selection == nil, selectionReady, articleCount > .zero, let page = selectionPage else { return }
        selection = FolderBatchSelection(page: page, preview: model.folderPreview)
    }

    func article(_ entry: Entry, preview: FolderPreview? = nil) -> some View {
        FolderArticle(model: model, entry: entry, mode: mode, preview: preview, selection: selection) { extending in
            guard selectionReady, model.folderArticle(entry, preview: preview) != nil,
                  selection?.toggle(entry, from: preview, extending: extending,
                                    direct: model.folderArticles, expanded: expandedRows) == true else {
                rejectSelection()
                return
            }
        }
    }

    func selectAll() {
        guard selectionReady,
              selection?.toggleAll(direct: model.folderArticles, expanded: expandedRows) == true else {
            rejectSelection()
            return
        }
    }

    func perform(_ action: FolderBatchSelection.Action) {
        guard selectionReady, let selection, let live = model.scopedShelf, let liveIndex = model.scopedIndex,
              selection.permits(action, in: live, index: liveIndex, scope: model.scope, preview: model.folderPreview)
        else { rejectSelection(); return }
        let ids = selection.ids
        Desktop.log.info("Opening folder batch action, articles: \(ids.count, privacy: .public)")
        switch action {
        case .move: model.panel = .organize(live.library, .moveDocuments(ids))
        case .addTags: model.panel = .organize(live.library, .addTags(ids))
        case .removeTags: model.panel = .organize(live.library, .removeTags(ids))
        case .share: model.panel = .selection(live.library, ids, nil)
        }
    }

    func rejectSelection() {
        Desktop.log.warning("Rejected stale folder selection")
        selection = nil
        model.notify(FolderBatchUI.stale)
    }
}
