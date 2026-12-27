import SwiftUI
import IsleCore
import OSLog

private enum HomeShortcutUI {
    static let customize = "自定义首页"
    static let configureIcon = "slider.horizontal.3"
    static let folders = "常用文件夹"
    static let favorites = "收藏"
    static let recent = "最近编辑"
    static let manage = "管理常用文件夹"
    static let search = "按名称或上级/下级查找"
    static let noResults = "没有匹配的文件夹"
    static let pinHint = "与侧栏置顶同步，仅保存在本机"
    static let explanation = "仅在当前知识库显示有内容的入口。"
    static let recentHint = "按本库已保存文章的更新时间排列，含导入，最多显示 \(LibraryHomeLinks.recentLimit) 篇。"
    static let recentIcon = "clock.arrow.circlepath"
    static let foldersIcon = "folder"
    static let chevron = "chevron.down"
    static let width: CGFloat = 346
    static let listHeight: CGFloat = 214
    static let maxBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
}

private extension LibraryHomeSection {
    var title: String {
        switch self {
        case .folders: HomeShortcutUI.folders
        case .recent: HomeShortcutUI.recent
        case .favorites: HomeShortcutUI.favorites
        }
    }

    var icon: String {
        switch self {
        case .folders: HomeShortcutUI.foldersIcon
        case .recent: HomeShortcutUI.recentIcon
        case .favorites: FolderPageLayout.bookmark
        }
    }
}

private extension Workspace {
    func homeSource(_ shelf: Shelf) -> Shelf? {
        guard scope == .library(shelf.id), showingHome, browsing, activeEditorID == nil, panel == nil,
              !inProgress, let live = scopedShelf, live.mode == shelf.mode, let current = scopedIndex,
              current.matches(shelf.library), current.matches(live.library) else {
            Desktop.log.warning("Ignored a stale home shortcut")
            notify(FolderBrowsePolicy.unavailable)
            return nil
        }
        return live
    }
}

/// An empty section occupies no space. Settings stay accessible in the root
/// toolbar even when every section is hidden.
struct LibraryHomeShortcuts: View {
    private typealias UI = HomeShortcutUI
    private typealias Layout = FolderPageLayout
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let index: LibraryIndex
    @UIState private var shown: LibraryHomeSection?

    var body: some View {
        let links = LibraryHomeLinks(shelf: shelf, index: index, state: model.local)
        if !links.sections.isEmpty {
            HStack(spacing: Layout.inline) {
                ForEach(links.sections) { section in
                    Button { shown = section } label: {
                        HStack(spacing: Layout.small) {
                            Image(systemName: section.icon).foregroundStyle(Ink.accent)
                            Text(section.title)
                            Image(systemName: UI.chevron).font(.caption2).foregroundStyle(Ink.secondary)
                        }
                        .font(.callout).padding(.horizontal, Layout.inline).frame(height: Layout.actionSize)
                        .background(shown == section ? Ink.selected : Ink.wash,
                                    in: RoundedRectangle(cornerRadius: Layout.tagCorner))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).fixedSize()
                    .help(section == .recent ? UI.recentHint : section.title)
                    .popover(isPresented: Binding(get: { shown == section }, set: { visible in
                        if !visible && shown == section { shown = nil }
                    })) {
                        popover(section, links: links)
                    }
                }
            }.disabled(model.inProgress)
        }
    }

    private func popover(_ section: LibraryHomeSection, links: LibraryHomeLinks) -> some View {
        VStack(alignment: .leading, spacing: Layout.inline) {
            Text(section.title).font(.headline)
            if section == .recent {
                Text(UI.recentHint).font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.small) {
                    if section == .folders {
                        ForEach(links.folders) { folder in
                            let path = index.compactPath(to: folder.id)
                            let icon = model.browserIcon(in: shelf, folder: folder, defaultFolder: UI.foldersIcon)
                            Button {
                                shown = nil
                                let target = Scope.folder(shelf.id, folder.id)
                                guard model.homeSource(shelf) != nil, model.local.pinned?.contains(target) == true else { return }
                                model.openFolder(target)
                            } label: {
                                Label { Text(verbatim: path) } icon: { BrowserPlaceIcon(display: icon, showDefault: true) }
                                    .lineLimit(Layout.single).truncationMode(.middle).help(path)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, Layout.small)
                                    .contentShape(Rectangle())
                            }
                        }
                    } else {
                        ForEach(links.articles(in: section)) { entry in
                            Button { open(entry, from: section) } label: {
                                VStack(alignment: .leading, spacing: Layout.tagPadding) {
                                    Text(verbatim: entry.doc.title).fontWeight(.medium).lineLimit(Layout.single)
                                    HStack(spacing: Layout.small) {
                                        Text(verbatim: model.searchPath(for: entry)).lineLimit(Layout.single)
                                            .truncationMode(.middle)
                                        Spacer(minLength: .zero)
                                        Text(entry.doc.modified.formatted(Desktop.dateFormat)).fixedSize()
                                    }.font(.caption).foregroundStyle(Ink.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, Layout.small)
                                .contentShape(Rectangle())
                            }.help(model.searchPath(for: entry) + FolderBrowsePolicy.pathSeparator + entry.doc.title)
                        }
                    }
                }.buttonStyle(.plain)
            }.frame(maxHeight: UI.listHeight)
        }.padding(Layout.inset).frame(width: UI.width)
    }

    private func open(_ entry: Entry, from section: LibraryHomeSection) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        shown = nil
        guard model.canSwitchEditor, let live = model.homeSource(shelf),
              model.local.homeVisible(section, in: live),
              section == .recent || model.local.favorites.contains(entry.id),
              entry.doc.folderID.map({ index.byID[$0] != nil }) ?? true,
              let current = FolderBrowsePolicy.current(entry, in: live, scope: .place(live.id, entry.doc.folderID))
        else { model.notify(FolderBrowsePolicy.staleArticle); return }
        model.presentFolderArticle(current, opening: TabOpening(modifiers: flags))
    }
}

struct LibraryHomeSettingsButton: View {
    private typealias UI = HomeShortcutUI
    private typealias Layout = FolderPageLayout
    @ObservedObject var model: Workspace
    let shelf: Shelf
    @UIState private var showing = false
    @UIState private var query = ""

    var body: some View {
        IconButton(UI.configureIcon, UI.customize) {
            query = ""
            showing = true
        }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: Layout.inline) {
                Text(UI.customize).font(.headline)
                Text(UI.explanation).font(.caption).foregroundStyle(Ink.secondary)
                HStack(spacing: Layout.gap) {
                    ForEach(LibraryHomeSection.allCases.filter { $0.available(in: shelf.mode) }) { section in
                        Toggle(section.title, isOn: Binding(
                            get: { model.local.homeVisible(section, in: shelf) },
                            set: { enabled in
                                guard let current = model.homeSource(shelf) else { return }
                                model.update { $0.setHomeVisible(enabled, section: section, in: current) }
                            }
                        )).toggleStyle(.checkbox).fixedSize()
                    }
                }
                if !shelf.library.folders.isEmpty {
                    Divider()
                    Text(UI.manage).font(.headline)
                    Text(UI.pinHint).font(.caption).foregroundStyle(Ink.secondary)
                    folderChoices
                }
            }.padding(Layout.inset).frame(width: UI.width)
        }
    }

    private var folderChoices: some View {
        let options = shelf.library.folderOptions().filter { $0.id != nil }
        let rows = Library.FolderOption.matching(options, query: query, includingDescendants: false)
        let pins = Set(model.local.pinned ?? [])
        return VStack(alignment: .leading, spacing: Layout.inline) {
            TextField(UI.search, text: $query).textFieldStyle(.roundedBorder)
                .onChange(of: query) { old, next in
                    if next.utf8.count > UI.maxBytes || next.count > Policy.maxQuery ||
                        next.rangeOfCharacter(from: .controlCharacters) != nil { query = old }
                }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.inline) {
                    if rows.isEmpty { Text(UI.noResults).foregroundStyle(Ink.secondary) }
                    ForEach(rows) { row in
                        if let id = row.id {
                            let key = Scope.folder(shelf.id, id)
                            let path = row.compactPath
                            Toggle(isOn: Binding(get: { pins.contains(key) }, set: { enabled in
                                guard model.homeSource(shelf) != nil,
                                      (model.local.pinned?.contains(key) == true) != enabled else { return }
                                model.togglePin(key)
                            })) {
                                Text(verbatim: path).lineLimit(Layout.single).truncationMode(.middle).help(path)
                            }.toggleStyle(.checkbox)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: UI.listHeight)
        }
    }
}
