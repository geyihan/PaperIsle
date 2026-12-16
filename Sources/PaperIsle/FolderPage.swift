import SwiftUI
import IsleCore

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
    static let nextIcon = "chevron.right"
    static let sortIcon = "arrow.up.arrow.down"
    static let articleIcon = "doc.text"
    static let shortcutIcon = "arrow.turn.up.right"
    static let removeIcon = "xmark"
    static let openIcon = "arrow.up.right"
    static let bookmark = "bookmark.fill"
    static let pin = "pin.fill"
    static let menuIcon = "ellipsis"
    static let folderIcon = "folder.fill"
    static let addIcon = "folder.badge.plus"
    static let actionSize: CGFloat = 30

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
    private var mode: FolderViewMode { model.folderView(in: model.scope) }
    private var folders: [LibraryFolder] { index.branches[model.currentFolderID] ?? [] }
    private var profile: FolderProfile? { model.currentFolderID.flatMap { index.byID[$0]?.profile } }
    private var summary: String {
        [profile?.owner, profile?.summary].compactMap { $0?.clean }.filter { !$0.isEmpty }
            .joined(separator: Labels.separator)
    }

    var body: some View {
        let articles = model.folderArticles
        let shortcuts = model.local.shortcutEntries(in: shelf, folderID: model.currentFolderID)
        VStack(alignment: .leading, spacing: .zero) {
            header
                .padding(.horizontal, Layout.edge)
                .padding(.top, Layout.headerTop)
                .padding(.bottom, Layout.edge)
            GeometryReader { pane in
                let width = pane.size.width - Layout.edge - Layout.edge
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Layout.sectionGap) {
                        if !folders.isEmpty {
                            VStack(alignment: .leading, spacing: Layout.gap) {
                                heading(Labels.folderTitle, count: folders.count)
                                LazyVGrid(columns: grid(width, count: folders.count, folders: true), spacing: spacing) {
                                    ForEach(folders) { folder in
                                        FolderTile(model: model, shelf: shelf, folder: folder, mode: mode,
                                                   children: index.branches[folder.id]?.count ?? .zero,
                                                   count: index.directCounts[folder.id] ?? .zero)
                                    }
                                }
                            }
                        }
                        if !articles.isEmpty {
                            VStack(alignment: .leading, spacing: Layout.gap) {
                                heading(folders.isEmpty ? Labels.articleTitle : Labels.directTitle, count: articles.count)
                                LazyVGrid(columns: grid(width, count: articles.count, folders: false), spacing: spacing) {
                                    ForEach(articles) { entry in
                                        FolderArticle(model: model, entry: entry, mode: mode)
                                    }
                                }
                            }
                        } else if model.busySearching {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        } else if folders.isEmpty && shortcuts.isEmpty {
                            empty
                        }
                        if let id = model.currentFolderID, !shortcuts.isEmpty {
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
                }
            }
        }
        .buttonStyle(.plain)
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
                Text(verbatim: model.scopeTitle).font(.system(size: Layout.title, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(model.scopeTitle)
                Text(shelf.mode.label).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
                Spacer(minLength: .zero)
                controls
            }
            if !summary.isEmpty {
                Text(verbatim: summary).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(Layout.summaryLines).help(summary)
            }
        }
    }

    private var controls: some View {
        let scope = model.scope
        return HStack(spacing: Layout.inline) {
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
        model.currentFolderID == nil ? BrowserPageLayout.menuHint : BrowserPageLayout.folderHint
    }

    private var empty: some View {
        VStack(spacing: Layout.inset) {
            BlankState(symbol: Layout.folderIcon,
                       title: model.currentFolderID == nil ? Labels.emptyLibrary : Labels.emptyFolder,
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
