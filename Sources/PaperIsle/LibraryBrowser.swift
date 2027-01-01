import SwiftUI
import IsleCore

enum BrowserLayout {
    static let inset: CGFloat = 24
    static let checkWidth: CGFloat = 22
    static let iconWidth: CGFloat = 24
    static let kindWidth: CGFloat = 82
    static let dateWidth: CGFloat = 84
    static let menuWidth: CGFloat = 28
    static let gap: CGFloat = 10
    static let rowHeight: CGFloat = 56
    static let folderHeight: CGFloat = 38
    static let directoryIconSize: CGFloat = 17
    static let directoryIconOpacity = 0.78
    static let librarySymbol = "books.vertical"
    static let shownAncestors = 2
    static let previewDepth = 4
    static let visibleLevels = 5
    static let indent: CGFloat = 9
    static let homeLinks = 3
    static let emptyTop: CGFloat = 44
}

extension Workspace {
    /// Resolve each folder against its own shelf, including inline previews
    /// and links to a folder outside the current selection.
    func browserIcon(in shelf: Shelf, folder: LibraryFolder? = nil,
                     defaultFolder: String = FolderIcon.folder.rawValue,
                     defaultTint: Color = Ink.accent) -> PlaceIconDisplay {
        let symbol = folder?.profile?.icon.rawValue ?? (folder == nil ? shelf.mode.placeSymbol : defaultFolder)
        return placeIcon(.place(shelf.id, folder?.id), defaultSymbol: symbol,
                         defaultTint: folder?.profile?.color.ink ?? defaultTint)
    }
}

/// Plain headers and breadcrumbs previously had no icon. Preserve that
/// spacing until the user picks a symbol or a color for the location.
struct BrowserPlaceIcon: View {
    let display: PlaceIconDisplay
    var showDefault = false
    var fallbackSymbol: String?

    var body: some View {
        if showDefault || display.hasCustomSymbol || display.hasCustomTint {
            Image(systemName: display.symbol).foregroundStyle(display.tint).accessibilityHidden(true)
        } else if let fallbackSymbol {
            Image(systemName: fallbackSymbol).accessibilityHidden(true)
        }
    }
}

/// Keep the home header, directory and recent visits on the same grid.
enum BrowserPageLayout {
    static let titleSize: CGFloat = 23
    static let top: CGFloat = 23
    static let bottom: CGFloat = 15
    static let titleGap: CGFloat = 7
    static let folderIcon: CGFloat = 26
    static let pathGap: CGFloat = 8
    static let commandGap: CGFloat = 12
    static let commandDivider: CGFloat = 15
    static let plainTitleSize: CGFloat = 28
    static let plainTop: CGFloat = 32
    static let plainBottom: CGFloat = 22
    static let plainHomeInset = BrowserLayout.inset
    static let plainCommandGap: CGFloat = 18
    static let separator = "  ·  "
    static let home = "首页"
    static let contents = "目录"
    static let menuHint = "知识库操作、共享与备份"
    static let folderHint = "文件夹操作与共享"

    static func summary(shelf: Shelf, index: LibraryIndex, folder: UUID?) -> String {
        let total = folder.map { index.counts[$0] ?? .zero } ?? index.totals
        let folders = folder == nil ? shelf.library.folders.count : index.branches[folder]?.count ?? .zero
        var parts = [shelf.mode.label]
        if total > .zero { parts.append("\(total) 篇文档") }
        if folders > .zero {
            parts.append(folder == nil ? "\(folders) 个文件夹" : "\(folders) 个子文件夹")
        }
        if folder == nil, index.sourceCount > .zero { parts.append("\(index.sourceCount) 份原件") }
        return parts.joined(separator: separator)
    }
}

struct BrowserPath: View {
    @Environment(\.paperStyle) private var paperStyle
    private typealias Layout = BrowserPageLayout

    @ObservedObject var model: Workspace
    var body: some View {
        if let shelf = model.scopedShelf {
            let path = model.scopedIndex?.path(to: model.currentFolderID) ?? []
            let libraryIcon = model.browserIcon(in: shelf)
            HStack(spacing: Layout.pathGap) {
                if !path.isEmpty {
                    IconButton(FolderPageLayout.backIcon, FolderBrowsePolicy.up) { model.openParentFolder() }
                }
                Button { model.showHome() } label: {
                    if paperStyle != .plain && !libraryIcon.hasCustomSymbol && !libraryIcon.hasCustomTint {
                        Label(shelf.displayName, systemImage: BrowserLayout.librarySymbol).lineLimit(FolderPageLayout.single)
                            .navigationTarget()
                    } else {
                        pathLabel(shelf.displayName, icon: libraryIcon)
                    }
                }.help(shelf.library.root.path)
                if model.showingOverview {
                    Image(systemName: FolderPageLayout.nextIcon).font(.caption2)
                    Text(FolderBrowsePolicy.overview).foregroundStyle(Ink.secondary)
                    pageLink(home: true)
                } else if path.isEmpty {
                    if paperStyle == .plain {
                        Divider().frame(height: Layout.commandDivider)
                        pageLink(home: true)
                        pageLink(home: false)
                    } else {
                        Picker("知识库视图", selection: Binding(get: { model.showingHome }, set: { switchPage($0) })) {
                            Text(Layout.home).tag(true)
                            Text(Layout.contents).tag(false)
                        }.navigationSegments().fixedSize()
                    }
                }
                if path.count > BrowserLayout.shownAncestors {
                    IconButton("ellipsis", "跳转文件夹 ⌘P") { model.panel = .jump }
                }
                ForEach(path.suffix(BrowserLayout.shownAncestors)) { folder in
                    Image(systemName: "chevron.right").font(.caption2)
                    Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
                        pathLabel(folder.name, icon: model.browserIcon(in: shelf, folder: folder))
                    }.help(FolderBrowsePolicy.browse + FolderBrowsePolicy.separator + folder.name)
                }
            }.buttonStyle(.plain)
        } else {
            if paperStyle == .plain {
                Text("知识库").foregroundStyle(Ink.secondary)
            } else {
                Label("知识库", systemImage: BrowserLayout.librarySymbol)
            }
        }
    }

    private func pathLabel(_ title: String, icon: PlaceIconDisplay) -> some View {
        HStack(spacing: FolderPageLayout.small) {
            BrowserPlaceIcon(display: icon)
            Text(verbatim: title).lineLimit(FolderPageLayout.single).truncationMode(.middle)
        }.navigationTarget()
    }

    private func switchPage(_ home: Bool) {
        if home { model.showHome() } else { model.showContents() }
    }

    private func pageLink(home: Bool) -> some View {
        let active = model.showingHome == home
        return Button { switchPage(home) } label: {
            Text(home ? Layout.home : Layout.contents)
                .fontWeight(active ? .semibold : .regular).foregroundStyle(active ? Ink.accent : Ink.secondary)
                .padding(.horizontal, MistLayout.interval).frame(height: PaperLayout.actionHeight)
                .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct BrowserCommands: View {
    @Environment(\.compactMainPane) private var compact
    @Environment(\.expandedBrowserCommands) private var expanded
    @ObservedObject var model: Workspace
    @Environment(\.paperStyle) private var paperStyle
    private typealias Layout = BrowserPageLayout

    var body: some View {
        let plain = paperStyle == .plain
        let inlineLibraries = !plain && expanded && !compact
        HStack(spacing: plain ? Layout.plainCommandGap : Layout.commandGap) {
            Button { model.panel = .quickOpen } label: {
                Label("快速打开", systemImage: Workbench.quickSymbol).navigationTarget()
            }.help(Workbench.quickHelp)
            if inlineLibraries {
                Divider().frame(height: Layout.commandDivider)
                libraryActions
                Divider().frame(height: Layout.commandDivider)
            }
            Menu {
                Button("导入文件…") { model.browseFiles() }
                Button(FolderOpeningUI.importFolder) { model.browseDirectory() }
                if let shelf = model.scopedShelf, shelf.mode.writable {
                    Button("同步访达文件夹…") { model.panel = .folderSync(shelf.library, model.currentFolderID) }
                }
                if !inlineLibraries {
                    Divider()
                    libraryActions
                }
            } label: {
                Label(plain ? "添加资料" : "导入资料", systemImage: "square.and.arrow.down")
            }
            .menuStyle(.borderlessButton).fixedSize()
            if plain {
                if !hasEmptyHomeActions { newNote.paperAction() }
            } else {
                newNote.foregroundStyle(Ink.accent)
            }
        }.labelStyle(PaneActionLabel(compact: compact)).buttonStyle(.plain).fixedSize().disabled(model.inProgress)
    }

    private var hasEmptyHomeActions: Bool {
        guard model.showingHome, let shelf = model.scopedShelf else { return false }
        return shelf.mode.writable && !model.busySearching && model.folderArticles.isEmpty &&
            model.local.shortcutEntries(in: shelf, folderID: model.currentFolderID).isEmpty &&
            model.scopedIndex?.branches[model.currentFolderID]?.isEmpty != false
    }

    @ViewBuilder private var libraryActions: some View {
        Button { model.panel = .create } label: { Label("新建知识库", systemImage: "books.vertical") }
        Button { model.browseDirectory() } label: {
            Label(FolderOpeningUI.open, systemImage: "folder.badge.plus")
        }.help(FolderOpeningUI.picker)
    }

    private var newNote: some View {
        Button { model.newDocument() } label: {
            Label("新建笔记", systemImage: "square.and.pencil").navigationTarget()
        }
    }
}

struct LibraryBrowser: View {
    @Environment(\.paperStyle) private var paperStyle
    private typealias Layout = BrowserPageLayout
    private var plain: Bool { paperStyle == .plain }
    @ObservedObject var model: Workspace
    @UIState private var anchor: EntryKey?

    private var children: [LibraryFolder] {
        guard model.query.clean.isEmpty, !model.filters.isRestricted else { return [] }
        return model.scopedIndex?.branches[model.currentFolderID] ?? []
    }
    private var limited: Bool {
        !model.query.clean.isEmpty || model.filters.isRestricted || !model.filters.recursive
    }
    private var summary: String {
        if let shelf = model.scopedShelf, let index = model.scopedIndex {
            if plain { return Layout.summary(shelf: shelf, index: index, folder: model.currentFolderID) }
            let total = model.currentFolderID.flatMap { index.counts[$0] } ?? (model.currentFolderID == nil ? index.totals : 0)
            let subtitle = model.currentFolderID == nil ? "\(index.branches[nil]?.count ?? 0) 个顶层文件夹　\(total) 篇文档　\(index.sourceCount) 份原件" :
                "\(index.branches[model.currentFolderID]?.count ?? 0) 个子文件夹　\(total) 篇文档"
            return subtitle + "　·　" + shelf.mode.label
        }
        if model.scope == .saved { return "仅显示本机收藏的文档" }
        if case let .smart(id) = model.scope, let rule = model.local.rules?.first(where: { $0.id == id }) {
            return "\(model.results.count) 篇文档　·　" + (rule.description.isEmpty ? "限定知识库" : rule.description)
        }
        return "\(model.shelves.count) 个知识库　\(model.shelves.reduce(0) { $0 + $1.library.documents.count }) 篇文档"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.showingHome, let shelf = model.scopedShelf, let index = model.scopedIndex {
                FolderPage(model: model, shelf: shelf, index: index, scope: model.scope).id(model.scope)
            } else {
                header.padding(.horizontal, plain && model.showingOverview ? Layout.plainHomeInset : BrowserLayout.inset)
                    .padding(.top, plain ? Layout.plainTop : Layout.top)
                    .padding(.bottom, plain && model.showingOverview ? Layout.plainBottom : Layout.bottom)
                if model.showingOverview, let shelf = model.scopedShelf {
                    Divider().padding(.horizontal, plain ? Layout.plainHomeInset : .zero)
                    LibraryHome(model: model, shelf: shelf).id(shelf.id)
                } else {
                    directory
                }
            }
        }.background(Ink.sheet)
        .onChange(of: model.scope) { _, _ in anchor = nil }
        .onChange(of: model.query) { _, _ in anchor = nil }
    }

    @ViewBuilder private var directory: some View {
        if model.checked.isEmpty {
            BrowserFilterBar(model: model).padding(.horizontal, BrowserLayout.inset).frame(height: 39)
        } else {
            SelectionActions(model: model).padding(.horizontal, BrowserLayout.inset).frame(height: 39)
        }
        Divider()
        if model.busySearching {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let issue = model.queryIssue {
            VStack(spacing: BrowserLayout.gap) {
                BlankState(symbol: "magnifyingglass", title: "搜索条件有误", detail: issue)
                HStack {
                    if (try? model.validateSearchScope(model.scope)) == nil {
                        Button("返回全部文档") { model.setScope(.all) }
                    } else {
                        Button("修改条件…") { model.panel = .advancedSearch }
                        Button("清空搜索") { model.query = "" }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let mode = model.local.presentation, mode != .list {
            AlternateLibraryView(model: model, mode: mode).id(model.scope)
        } else {
            contents
        }
    }

    private var header: some View {
        HStack(spacing: Layout.commandGap) {
            if let shelf = model.scopedShelf {
                let folder = model.currentFolderID.flatMap { model.scopedIndex?.byID[$0] }
                BrowserPlaceIcon(display: model.browserIcon(in: shelf, folder: folder), showDefault: folder != nil)
                    .font(.system(size: Layout.folderIcon))
            }
            VStack(alignment: .leading, spacing: Layout.titleGap) {
                Text(model.scopeTitle).font(.system(size: plain ? Layout.plainTitleSize : Layout.titleSize, weight: .semibold)).lineLimit(1).help(model.scopeTitle)
                Text(summary).font(plain ? .body : .callout).foregroundStyle(Ink.secondary).lineLimit(1).help(summary)
            }
            Spacer(minLength: 0)
            if limited, model.checked.isEmpty {
                Button { model.panel = .saveSearch } label: { Label("保存搜索", systemImage: "magnifyingglass.circle") }
                    .disabled(model.busySearching || model.queryIssue != nil)
            }
            if let shelf = model.scopedShelf {
                if !plain, !limited, model.checked.isEmpty {
                    Button { model.panel = .board(shelf, model.currentFolderID) } label: {
                        Label("看板", systemImage: Workbench.boardSymbol)
                    }.disabled(model.inProgress).help(Workbench.boardHelp)
                }
                if shelf.mode.writable || shelf.mode == .readOnly {
                    if plain { shelfAction(shelf).paperAction(primary: false) }
                    else { shelfAction(shelf) }
                }
                if model.checked.isEmpty {
                    if limited {
                        Button {
                            model.shareResults()
                        } label: { Label("分享结果", systemImage: "square.and.arrow.up") }
                            .disabled(model.busySearching || model.results.isEmpty)
                            .help("仅分享本次筛选得到的文档")
                    } else if !plain, shelf.mode.writable {
                        Menu {
                            Button(model.currentFolderID == nil ? "导出知识库副本…" : "分享文件夹副本…") {
                                if let folder = model.currentFolderID { model.shareFolder(shelf.library, folderID: folder) }
                                else { model.panel = .export(shelf.library) }
                            }
                            Divider()
                            PublicationButton(model: model, shelf: shelf, folderID: model.currentFolderID)
                            Button("管理发布…") { model.panel = .publications }
                        } label: { Label("分享", systemImage: "square.and.arrow.up") }
                            .fixedSize().help("导出一份副本，或发布到固定的共享文件夹")
                    } else if !plain {
                        Button {
                            if let folder = model.currentFolderID { model.shareFolder(shelf.library, folderID: folder) }
                            else { model.panel = .export(shelf.library) }
                        } label: { Label("分享", systemImage: "square.and.arrow.up") }
                            .help(model.currentFolderID == nil ? "分享知识库" : "分享当前文件夹及其所有子目录中的文档")
                    }
                }
                let hint = plain ? (model.currentFolderID == nil ? Layout.menuHint : Layout.folderHint) : "目录操作"
                Menu {
                    FolderActions(model: model, shelf: shelf, folderID: model.currentFolderID)
                    if plain, shelf.mode.writable {
                        Divider()
                        Button("管理发布…") { model.panel = .publications }
                    }
                } label: {
                    if plain {
                        Image(systemName: "ellipsis").frame(width: ControlLayout.width, height: ControlLayout.height)
                    } else {
                        Image(systemName: "ellipsis.circle").font(.title3)
                    }
                }.menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().help(hint).accessibilityLabel(hint)
            } else if case .smart(let id) = model.scope, let rule = model.local.rules?.first(where: { $0.id == id }) {
                Button("编辑规则…") { model.panel = .smart(rule) }
            } else {
                Button("管理知识库…") { model.showPreferences(.libraries) }
            }
        }.disabled(model.inProgress)
    }

    @ViewBuilder private func shelfAction(_ shelf: Shelf) -> some View {
        if shelf.mode == .readOnly {
            Button { model.panel = .subscription(shelf) } label: {
                let count = model.subscriptionCounts[shelf.id] ?? .zero
                Label(count == .zero ? "订阅更新" : "更新 \(count)", systemImage: "clock.arrow.circlepath")
            }
        } else if shelf.mode.writable {
            Button { model.startFolder() } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                .help("新建文件夹 ⇧⌘N")
        }
    }

    private var contents: some View {
        let folders = children
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if !limited, let shelf = model.scopedShelf, let id = model.currentFolderID,
                   let folder = model.scopedIndex?.byID[id] {
                    FolderHome(model: model, shelf: shelf, folder: folder)
                }
                if !folders.isEmpty, let shelf = model.scopedShelf {
                    ForEach(folders) { folder in
                        DirectoryLine(model: model, shelf: shelf, folder: folder)
                    }
                }
                if !model.results.isEmpty {
                    Section {
                        ForEach(model.results) { entry in
                            CatalogueRow(model: model, entry: entry, select: { toggle(entry) })
                        }
                    } header: { tableHeader }
                } else if folders.isEmpty {
                    DirectoryEmpty(model: model).padding(.top, BrowserLayout.emptyTop)
                }
            }.padding(.bottom, 14)
        }.id(model.scope)
    }

    private var tableHeader: some View {
        let libraryID = model.checked.first?.library ?? model.scope.libraryID
        let sameLibrary = libraryID != nil || Set(model.results.map(\.id.library)).count == 1
        let available = model.results.filter { libraryID == nil || $0.id.library == libraryID }
        let all = !model.checked.isEmpty && model.checked.count == available.count
        return HStack(spacing: BrowserLayout.gap) {
            Button { model.checked = all ? [] : Set(available.map(\.id)) } label: {
                Image(systemName: all ? "checkmark.square.fill" : (model.checked.isEmpty ? "square" : "minus.square.fill"))
                    .frame(width: BrowserLayout.checkWidth)
            }.buttonStyle(.plain).disabled(!sameLibrary)
                .help(sameLibrary ? "全选或取消当前库的结果" : "先勾选一篇文档，再全选同一库的结果")
                .accessibilityLabel(all ? "取消全选" : "全选文档")
            Text("文档名称").padding(.leading, 2)
            Spacer()
            Text("类型").frame(width: BrowserLayout.kindWidth, alignment: .leading)
            Text("更新时间").frame(width: BrowserLayout.dateWidth, alignment: .leading)
            Color.clear.frame(width: BrowserLayout.menuWidth)
        }.font(.caption).foregroundStyle(Ink.secondary).frame(height: 30)
            .padding(.horizontal, BrowserLayout.inset).background(Ink.chrome)
            .overlay(alignment: .bottom) { Divider() }
    }

    private func toggle(_ entry: Entry) {
        if let first = model.checked.first, first.library != entry.library.id {
            model.notify("批量整理限同一知识库，请先取消当前选择")
            return
        }
        let list = model.results
        if NSEvent.modifierFlags.contains(.shift), let anchor,
           let start = list.firstIndex(where: { $0.id == anchor }),
           let end = list.firstIndex(where: { $0.id == entry.id }) {
            model.checked.formUnion(list[min(start,end)...max(start,end)].filter { $0.library.id == entry.library.id }.map(\.id))
        } else if !model.checked.insert(entry.id).inserted {
            model.checked.remove(entry.id)
        }
        anchor = entry.id
    }
}

private struct BrowserFilterBar: View {
    @ObservedObject var model: Workspace
    var body: some View {
        HStack(spacing: 16) {
            if !model.query.clean.isEmpty || model.filters.isRestricted || !model.filters.recursive || model.scope == .saved {
                Text("\(model.results.count) 篇").font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary).fixedSize()
            }
            Menu {
                ForEach(LibraryKind.allCases, id: \.self) { kind in
                    if kind != .root || model.currentFolderID == nil {
                        Button { model.filters.kind = kind } label: {
                            if model.filters.kind == kind { Label(kind.rawValue, systemImage: "checkmark") }
                            else { Text(kind.rawValue) }
                        }
                    }
                }
            } label: {
                Label(model.filters.kind.rawValue, systemImage: "line.3.horizontal.decrease")
            }.menuStyle(.borderlessButton).fixedSize().help("按文档类型或归档状态筛选")
            if let tag = model.filters.tag {
                Button { model.filters.tag = nil } label: {
                    HStack { Text("#" + tag).lineLimit(1); Image(systemName: "xmark") }
                }.buttonStyle(.plain).foregroundStyle(Ink.accent)
            }
            Spacer(minLength: 0)
            if model.scopedShelf != nil, model.scopedIndex?.branches[model.currentFolderID] != nil {
                Toggle("包含子目录", isOn: $model.filters.recursive).toggleStyle(.checkbox).fixedSize()
            }
            let ranked = !model.query.clean.isEmpty && model.relevance
            Menu {
                if !model.query.clean.isEmpty {
                    Button { model.orderByRelevance() } label: {
                        if ranked { Label("相关度", systemImage: "checkmark") }
                        else { Text("相关度") }
                    }
                    Divider()
                }
                ForEach(LibraryOrder.allCases, id: \.self) { order in
                    Button { model.orderBy(order) } label: {
                        if !ranked && (model.local.order ?? .latest) == order { Label(order.rawValue, systemImage: "checkmark") }
                        else { Text(order.rawValue) }
                    }
                }
            } label: {
                Label(ranked ? "相关度" : (model.local.order ?? .latest).rawValue, systemImage: "arrow.up.arrow.down")
            }.menuStyle(.borderlessButton).fixedSize().help("文档排序")
            Menu {
                ForEach(LibraryViewMode.allCases, id: \.self) { mode in
                    Button {
                        model.update { $0.presentation = mode }
                    } label: {
                        Label(mode.rawValue, systemImage: (model.local.presentation ?? .list) == mode ? "checkmark" : mode.symbol)
                    }
                }
            } label: {
                let current = model.local.presentation ?? .list
                Label(current.rawValue, systemImage: current.symbol)
            }.menuStyle(.borderlessButton).fixedSize().help("切换文档视图")
        }.font(.callout).foregroundStyle(Ink.secondary)
    }
}

private struct SelectionActions: View {
    @ObservedObject var model: Workspace
    var body: some View {
        let ids = Set(model.checked.map(\.document))
        HStack(spacing: 14) {
            Text("已选 \(ids.count) 篇").foregroundStyle(Ink.accent)
            if let shelf = model.shelves.first(where: { $0.id == model.checked.first?.library }) {
                if shelf.mode.writable {
                    Button("移动到…") { model.panel = .organize(shelf.library, .moveDocuments(ids)) }
                    Button("添加标签…") { model.panel = .organize(shelf.library, .addTags(ids)) }
                    Button("移除标签…") { model.panel = .organize(shelf.library, .removeTags(ids)) }
                }
                Button("分享选集…") { model.panel = .selection(shelf.library, ids, nil) }
                Button(TopicUI.entry) { model.showTopic() }
                    .disabled(!model.canOpenTopic).help(TopicUI.selectionHint)
            }
            Spacer()
            Button("取消选择") { model.checked.removeAll() }
        }.buttonStyle(.plain).font(.callout.weight(.medium))
    }
}

/// Use the same recovery actions in every directory presentation.
struct DirectoryEmpty: View {
    @ObservedObject var model: Workspace

    var body: some View {
        VStack(spacing: BrowserLayout.gap) {
            if !model.query.clean.isEmpty || model.filters.isRestricted || !model.filters.recursive {
                BlankState(symbol: "magnifyingglass", title: "没有匹配的文档", detail: "当前范围为「\(model.scopeTitle)」。")
                Button("清除搜索与筛选") { model.filters = LibraryFilter(); model.query = "" }
            } else if case .smart(let id) = model.scope {
                BlankState(symbol: "line.3.horizontal.decrease.circle", title: "暂无匹配的文档",
                           detail: "新内容符合条件后会自动出现在这里。")
                if let rule = model.local.rules?.first(where: { $0.id == id }) {
                    Button("编辑规则…") { model.panel = .smart(rule) }
                }
            } else if model.scope == .saved {
                BlankState(symbol: "bookmark", title: "还没有收藏", detail: "阅读时点按书签即可收藏到本机。")
                Button("浏览全部文档") { model.setScope(.all) }
            } else if model.scopedIndex?.branches[model.currentFolderID]?.isEmpty == false {
                BlankState(symbol: "folder", title: "当前范围内没有文档", detail: "切换到列表可浏览子文件夹。")
                Button("浏览子文件夹") { model.update { $0.presentation = .list } }
            } else if model.scopedShelf?.mode.writable == false {
                BlankState(symbol: "folder", title: "目录为空", detail: "当前知识库以只读方式挂载。")
            } else {
                BlankState(symbol: "folder", title: "这个目录还是空的", detail: "拖入资料或整个文件夹，也可以从一篇笔记开始。")
                StartWritingActions(model: model)
            }
        }.frame(maxWidth: .infinity)
    }
}

struct StartWritingActions: View {
    @ObservedObject var model: Workspace
    @Environment(\.paperStyle) private var paperStyle

    var body: some View {
        HStack(spacing: BrowserLayout.gap) {
            if paperStyle == .plain {
                newNote.paperAction()
                importFolder.paperAction(primary: false)
            } else {
                importFolder.buttonStyle(.bordered)
                newNote.mistPrimaryAction()
            }
        }.disabled(model.inProgress)
    }

    private var importFolder: some View {
        Button { model.browseDirectory() } label: { Label(FolderOpeningUI.importFolder, systemImage: FolderOpeningUI.folder) }
    }

    private var newNote: some View {
        Button { model.newDocument() } label: { Label("新建笔记", systemImage: "square.and.pencil") }
    }
}
