import SwiftUI
import IsleCore

enum SidebarLayout {
    static let outerInset: CGFloat = 11
    static let inset: CGFloat = 9
    static let iconWidth: CGFloat = 19
    static let gap: CGFloat = 8
    static let rowHeight: CGFloat = 30
    static let rowSpacing: CGFloat = 3
    static let selectionRadius = ControlLayout.radius
    static let sectionGap: CGFloat = 14
    static let heading = Font.system(size: 12, weight: .medium)
    static let disclosureWidth = ControlLayout.height
    static let disclosureIcon: CGFloat = 11
}

enum PlainSidebarLayout {
    // Let the wider disclosure slot use the margin, keeping room for both activity badges.
    static let outerInset = PaperLayout.sideInset + MistLayout.compact
    // Match the leading edge of LibraryBranch's root labels, including the disclosure slot.
    static let inset = SidebarLayout.disclosureWidth - MistLayout.compact
    static let gap: CGFloat = 5
    static let rowHeight = PaperLayout.commandHeight
    static let rowSpacing: CGFloat = 2
    static let selectionRadius = PaperLayout.cornerRadius
    static let badgeSpacing: CGFloat = 3
    static let badgeLimit = 99
    static let more = "更多选项"
    static let moreSymbol = "ellipsis"
    static let moreHelp = "草稿箱、我的摘录、模板中心和订阅更新"
    static let separator = " · "
}

enum SidebarAction {
    static let drafts = "草稿箱", draftIcon = "doc.badge.clock"
    static let updates = "订阅更新", updateIcon = "tray"
    static let importTitle = "导入资料", importIcon = "square.and.arrow.down"
    static let importHelp = "选择文件，可批量导入 ⌘O"
    static let footerGap: CGFloat = 8
    static let footerInset: CGFloat = 5
}

/// Keep the two counters distinct when their actions are in the menu.
struct SidebarActivity: View {
    let drafts: Int
    let updates: Int

    var isEmpty: Bool { drafts <= .zero && updates <= .zero }

    var detail: String {
        [drafts > .zero ? "\(SidebarAction.drafts) \(drafts)" : nil,
         updates > .zero ? "\(SidebarAction.updates) \(updates)" : nil]
            .compactMap { $0 }.joined(separator: PlainSidebarLayout.separator)
    }

    var body: some View {
        HStack(spacing: PlainSidebarLayout.gap) {
            badge(drafts, symbol: SidebarAction.draftIcon, color: Ink.secondary)
            badge(updates, symbol: SidebarAction.updateIcon, color: Ink.accent)
        }
        .font(.caption2.monospacedDigit()).fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel(detail)
    }

    @ViewBuilder private func badge(_ value: Int, symbol: String, color: Color) -> some View {
        if value > .zero {
            HStack(spacing: PlainSidebarLayout.badgeSpacing) {
                Image(systemName: symbol)
                Text(verbatim: value > PlainSidebarLayout.badgeLimit ? "\(PlainSidebarLayout.badgeLimit)+" : String(value))
            }.foregroundStyle(color)
        }
    }
}

/// Reserve the same symbol column for all shortcuts, including compound SF Symbols.
struct SidebarLabel: View {
    let title: String
    let symbol: String
    var active = false
    var count: Int?
    var emphasizedCount = false
    var iconTint: Color?
    var activity: SidebarActivity?
    @Environment(\.paperStyle) private var paperStyle
    @Environment(\.isEnabled) private var enabled
    @UIState private var hovered = false

    var body: some View {
        let plain = paperStyle == .plain
        HStack(spacing: plain ? PlainSidebarLayout.gap : SidebarLayout.gap) {
            Image(systemName: symbol)
                .frame(width: SidebarLayout.iconWidth)
                .foregroundStyle(iconTint ?? (active ? Ink.accent : Ink.secondary))
                .accessibilityHidden(true)
            Group {
                if plain {
                    Text(title).foregroundStyle(active ? Ink.accent : Ink.secondary)
                        .fontWeight(active ? .semibold : .regular)
                }
                else { Text(title) }
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if plain, let activity, !activity.isEmpty { activity }
            if let count, count > .zero {
                Text("\(count)").font(.caption.monospacedDigit()).lineLimit(1)
                    .foregroundStyle(emphasizedCount || (plain && active) ? Ink.accent : Ink.secondary)
            }
        }
        .font(.body)
        .padding(.leading, plain ? PlainSidebarLayout.inset : SidebarLayout.inset)
        .padding(.trailing, SidebarLayout.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: plain ? PlainSidebarLayout.rowHeight : SidebarLayout.rowHeight)
        .background(active ? Ink.selected : (enabled && hovered ? Ink.wash : .clear),
                    in: RoundedRectangle(cornerRadius: plain ? PlainSidebarLayout.selectionRadius : SidebarLayout.selectionRadius))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

struct Sidebar: View {
    @ObservedObject var model: Workspace
    @FocusState private var searching: Bool
    @Environment(\.paperStyle) private var paperStyle
    private var plain: Bool { paperStyle == .plain }
    private var outerInset: CGFloat { plain ? PlainSidebarLayout.outerInset : SidebarLayout.outerInset }
    private var activity: SidebarActivity {
        SidebarActivity(drafts: model.drafts?.items.count ?? .zero,
                        updates: model.subscriptionCounts.values.reduce(.zero, +))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: plain ? PlainSidebarLayout.gap : SidebarLayout.gap) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(searching ? Ink.accent : Ink.secondary).frame(width: SidebarLayout.iconWidth)
                TextField(model.scope == .all ? "搜索全部知识库" : "搜索当前范围", text: Binding(
                    get: { model.query }, set: { text in
                        guard text != model.query else { return }
                        model.showDirectory()
                        model.query = text
                    }
                ))
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { model.showDirectory(); model.query = ""; searching = false }
                    .onSubmit {
                        if model.submitSearch() { searching = false }
                    }
                if !model.query.isEmpty {
                    Button { model.showDirectory(); model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help("清空搜索")
                }
                Button { model.panel = .advancedSearch } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.plain).foregroundStyle(Ink.secondary)
                    .help("高级搜索 ⌥⌘F").accessibilityLabel("高级搜索")
            }
            .padding(.leading, plain ? PlainSidebarLayout.inset : SidebarLayout.inset)
            .padding(.trailing, SidebarLayout.inset)
            .frame(height: plain ? PlainSidebarLayout.rowHeight : SidebarLayout.rowHeight)
            .background(searching ? Ink.sheet : (plain ? Ink.chrome : Ink.wash),
                        in: RoundedRectangle(cornerRadius: plain ? PlainSidebarLayout.selectionRadius : SidebarLayout.selectionRadius))
            .overlay {
                if searching {
                    RoundedRectangle(cornerRadius: plain ? PlainSidebarLayout.selectionRadius : SidebarLayout.selectionRadius)
                        .strokeBorder(Ink.accent, lineWidth: MistLayout.separator).allowsHitTesting(false)
                }
            }
            .padding(.vertical, SidebarLayout.sectionGap)
            .onChange(of: model.browsing) { _, browsing in
                if !browsing { searching = false }
            }
            .onChange(of: model.requestSearch, initial: true) { _, token in
                guard let token else { return }
                Task { @MainActor in
                    guard model.requestSearch == token, !model.focus else { return }
                    searching = true
                    model.requestSearch = nil
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: plain ? PlainSidebarLayout.rowSpacing : SidebarLayout.rowSpacing) {
                    row(.all, icon: .all)
                    row(.all, icon: .recent)
                    row(.saved, icon: .saved)
                    if !plain { draftButton }
                    Button { model.showPlans() } label: {
                        navigationLabel(.plans)
                    }.buttonStyle(.plain).disabled(model.inProgress).help(PlanPolicy.help)
                        .contextMenu { PlaceIconButton(model: model, target: .sidebar(.plans)) }
                    if model.omniEnabled {
                        Button { model.showPlans(startToday: true) } label: {
                            navigationLabel(.today)
                        }.buttonStyle(.plain).disabled(model.inProgress).help(OmniTodayUI.hint)
                            .contextMenu { PlaceIconButton(model: model, target: .sidebar(.today)) }
                    }
                    Button { model.panel = .checklist(nil) } label: {
                        navigationLabel(.checklist)
                    }.buttonStyle(.plain).disabled(model.inProgress).help(Workbench.checklistHelp)
                        .contextMenu { PlaceIconButton(model: model, target: .sidebar(.checklist)) }
                    if plain { moreMenu } else { otherButtons }
                    PinnedFolders(model: model)
                    HeaderLabel(title: "知识库") {
                        IconButton("magnifyingglass", "跳转文件夹 ⌘P") { model.panel = .jump }
                        Menu {
                            Button("新建知识库…") { model.panel = .create }
                            Button(FolderOpeningUI.open) { model.browseDirectory() }
                            Button("新建智能文件夹…") { model.panel = .smart(.init()) }
                            Button("管理发布…") { model.panel = .publications }
                            Divider()
                            Button("全部折叠") { model.expanded.removeAll() }
                        } label: { Image(systemName: "plus").frame(width: ControlLayout.width, height: ControlLayout.height) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("添加知识库")
                    }
                    ForEach(model.shelves) { shelf in
                        LibraryBranch(model: model, shelf: shelf)
                    }
                    if !model.savedSearches.isEmpty {
                        HeaderLabel(title: "已存搜索") { EmptyView() }
                        ForEach(model.savedSearches) { search in
                            SavedSearchRow(model: model, item: search)
                        }
                    }
                    HeaderLabel(title: "智能文件夹") {
                        IconButton("plus", "新建智能文件夹") { model.panel = .smart(.init()) }
                    }
                    ForEach(model.local.rules ?? []) { rule in
                        smartRow(rule)
                    }
                    if (model.local.rules ?? []).isEmpty {
                        Button {
                            model.panel = .smart(.init(name: "最近更新", window: .recent))
                        } label: {
                            SidebarLabel(title: "按条件收集文档…", symbol: PlaceIconCatalog.smart)
                        }.buttonStyle(.plain).foregroundStyle(Ink.secondary)
                    }
                    TagSidebar(model: model)
                }
            }
            footer
        }
        .padding(.horizontal, outerInset).padding(.bottom, outerInset)
        .frame(maxHeight: .infinity).background { MistSidebar() }
    }

    private var moreMenu: some View {
        let badges = activity
        return Menu {
            draftButton
            otherButtons
            Divider()
            PlaceIconButton(model: model, target: .sidebar(.more))
        } label: {
            navigationLabel(.more, activity: badges)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .help(badges.isEmpty ? PlainSidebarLayout.moreHelp : badges.detail)
        .accessibilityLabel(PlainSidebarLayout.more).accessibilityValue(badges.detail)
    }

    private var draftButton: some View {
        shortcut(.drafts, panel: .drafts(nil),
                 count: model.drafts?.items.count)
            .disabled(model.inProgress).help("继续未保存的编辑 ⇧⌘D")
    }

    @ViewBuilder private var otherButtons: some View {
        shortcut(.clippings, panel: .clippings(nil)).help("查看、检索和导出本机摘录 ⇧⌘L")
        shortcut(.templates, panel: .templates(nil)).help("浏览模板或从模板新建文档 ⌥⌘N")
        shortcut(.updates, panel: .subscriptions,
                 count: activity.updates, emphasized: true)
            .disabled(model.inProgress).help("查看只读知识库的更新")
        if model.publications?.items.isEmpty == false {
            shortcut(.publications, panel: .publications)
                .disabled(model.inProgress).help("查看和更新已发布的共享目录")
        }
    }

    @ViewBuilder private func shortcut(_ icon: SidebarIcon, panel: Panel,
                                       count: Int? = nil, emphasized: Bool = false) -> some View {
        if plain {
            let title = icon.item.title
            let name = count.flatMap { $0 > .zero ? title + PlainSidebarLayout.separator + String($0) : nil } ?? title
            let appearance = model.navigationIcon(icon)
            Button { model.panel = panel } label: { Label(name, systemImage: appearance.symbol) }
        } else {
            Button { model.panel = panel } label: {
                navigationLabel(icon, count: count, emphasized: emphasized)
            }.buttonStyle(.plain)
                .contextMenu { PlaceIconButton(model: model, target: .sidebar(icon)) }
        }
    }

    @ViewBuilder private var footer: some View {
        Divider().padding(.vertical, SidebarAction.footerGap)
        if !plain {
            Button { model.browseFiles() } label: {
                SidebarLabel(title: SidebarAction.importTitle, symbol: SidebarAction.importIcon)
            }.buttonStyle(.plain).help(SidebarAction.importHelp)
        }
        HStack(spacing: .zero) {
            if plain {
                IconButton(SidebarAction.importIcon, SidebarAction.importTitle + PlainSidebarLayout.separator + SidebarAction.importHelp) {
                    model.browseFiles()
                }
            }
            IconButton("gearshape", "设置 ⌘,") { model.panel = .settings }
            IconButton("arrow.clockwise", "刷新 ⌘R") { model.refresh() }.disabled(model.inProgress)
            IconButton("trash", "回收站") { model.panel = .recovery }
            Spacer(minLength: .zero)
            Text(model.indexStatus.rawValue).font(.caption).foregroundStyle(Ink.secondary).fixedSize()
            if !plain {
                Image(systemName: "internaldrive").foregroundStyle(Ink.secondary).padding(.horizontal, MistLayout.gap)
            }
        }.padding(.top, plain ? .zero : SidebarAction.footerInset)
    }

    private func navigationLabel(_ icon: SidebarIcon, active: Bool = false, count: Int? = nil,
                                 emphasized: Bool = false, activity: SidebarActivity? = nil) -> some View {
        let appearance = model.navigationIcon(icon, active: active)
        return SidebarLabel(title: icon.item.title, symbol: appearance.symbol, active: active,
                            count: count, emphasizedCount: emphasized, iconTint: appearance.tint, activity: activity)
    }

    private func row(_ value: Scope, icon: SidebarIcon) -> some View {
        let recent = icon == .recent
        let active = model.scope == value && model.showingRecent == recent
        return Button { if recent { model.showRecent() } else { model.setScope(value) } } label: {
            navigationLabel(icon, active: active)
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .contextMenu { PlaceIconButton(model: model, target: .sidebar(icon)) }
    }

    private func smartRow(_ rule: SmartRule) -> some View {
        let key = Scope.smart(rule.id)
        let active = model.scope == key && !model.showingRecent
        let appearance = model.placeIcon(key, defaultSymbol: PlaceIconCatalog.smart, defaultTint: active ? Ink.accent : Ink.secondary)
        return Button { model.setScope(key) } label: {
            SidebarLabel(title: rule.name, symbol: appearance.symbol, active: active, iconTint: appearance.tint)
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .contextMenu {
                PlaceIconButton(model: model, target: .place(key))
                Button("编辑规则…") { model.panel = .smart(rule) }
            }
    }
}

private struct PinnedFolders: View {
    @ObservedObject var model: Workspace
    var body: some View {
        let visible = (model.local.pinned ?? []).filter { key in
            guard let lib = key.libraryID, let folder = key.folderID else { return false }
            return model.indexes[lib]?.byID[folder] != nil
        }
        if !visible.isEmpty {
            HeaderLabel(title: "置顶") { EmptyView() }
            ForEach(visible, id: \.self) { key in
                if let lib = key.libraryID, let id = key.folderID, let folder = model.indexes[lib]?.byID[id] {
                    let active = model.scope == key
                    let icon = model.placeIcon(key, defaultSymbol: FolderPageLayout.pin,
                                               defaultTint: folder.profile?.color.ink ?? (active ? Ink.accent : Ink.secondary))
                    Button { model.openFolder(key) } label: {
                        SidebarLabel(title: folder.name, symbol: icon.symbol, active: active, iconTint: icon.tint)
                    }.buttonStyle(.plain).help(model.indexes[lib]?.compactPath(to: id) ?? folder.name)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .contextMenu {
                        PlaceIconButton(model: model, target: .place(key))
                        Button("取消置顶") { model.togglePin(key) }
                    }
                }
            }
        }
    }
}

private struct HeaderLabel<Control: View>: View {
    let title: String
    @ViewBuilder let control: () -> Control
    var body: some View {
        HStack {
            Text(title).font(SidebarLayout.heading).padding(.leading, SidebarLayout.inset)
            Spacer()
            control()
        }.frame(height: ControlLayout.height).foregroundStyle(Ink.secondary)
            .padding(.top, SidebarLayout.sectionGap)
    }
}

struct DocumentList: View {
    @ObservedObject var model: Workspace
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(model.scopeTitle).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if model.busySearching { ProgressView().controlSize(.small) }
                else { Text("\(model.results.count) 篇").font(.callout).foregroundStyle(Ink.secondary).fixedSize() }
                IconButton("square.and.pencil", "新建笔记 ⌘N") { model.newDocument() }
            }.frame(height: 55).padding(.leading, 19).padding(.trailing, 10)
            if model.filters.isRestricted || !model.filters.recursive {
                Button("清除分类筛选") { model.filters = LibraryFilter() }
                    .buttonStyle(.link).font(.caption).padding(.bottom, 8)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.results) { entry in
                            documentRow(entry)
                        }
                    }.padding(.horizontal, 9)
                }
                .onChange(of: model.current) { _, key in if let key { proxy.scrollTo(key) } }
            }
        }
        .frame(maxHeight: .infinity).background(Ink.chrome)
    }

    private func documentRow(_ entry: Entry) -> some View {
        let selected = model.current == entry.id
        let details = "\(entry.doc.title) · \(entry.libraryName) · \(entry.mode.label)"
        return Button { model.choose(entry.id) } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 4) {
                    Text(entry.doc.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        .foregroundStyle(selected ? Ink.accent : Ink.primary)
                    Spacer(minLength: 0)
                    if model.local.favorites.contains(entry.id) {
                        Image(systemName: "bookmark.fill").font(.caption).foregroundStyle(Ink.accent)
                    }
                }
                SearchPreview(hit: model.searchHit(for: entry.id), library: model.scope.libraryID == nil ? entry.libraryName : nil,
                              fallback: entry.listPreview(for: "", in: model.scope)).font(.system(size: 12))
                    .foregroundStyle(Ink.secondary).lineLimit(1)
            }
            .padding(.horizontal, 11).frame(height: 70)
            .contentShape(Rectangle())
            .background(selected ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .bottom) {
                if !selected { Rectangle().fill(Ink.edge).frame(height: 1).padding(.horizontal, 10) }
            }
        }
        .buttonStyle(.plain).id(entry.id)
        .draggable(DocumentTransfer(libraryID: entry.library.id, revision: entry.library.revision, ids: [entry.doc.id]))
        .help(details)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { EntryActions(model: model, entry: entry) }
    }
}
