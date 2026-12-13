import SwiftUI
import IsleCore

private enum HomeLayout {
    static let columnThreshold: CGFloat = 610
    static let columnGap: CGFloat = 32
    static let sectionGap: CGFloat = 18
    static let rowGap: CGFloat = 4
    static let iconSize: CGFloat = 15
    static let folderWidth: CGFloat = 190
    static let folderLimit = BrowserLayout.homeLinks * 2
    static let plainSectionGap: CGFloat = 26
    static let plainHeading: CGFloat = 17
    static let plainDocument: CGFloat = 15
    static let plainDetailGap: CGFloat = 9
    static let emptyGap: CGFloat = 14
    static let emptyTop: CGFloat = 22
    static let emptyTitle: CGFloat = 20
    static let emptyHint = "将文件或文件夹拖到这里，也可以直接新建笔记。"
    static let readOnlyHint = "此知识库为只读，刷新后可以查看新增的文档。"
    static let detailGap: CGFloat = 7
    static let scopeWidth: CGFloat = 168
    static let pinned = "置顶文档"
    static let reading = "最近阅读"
    static let folders = "常用文件夹"
    static let rootFolders = "顶层文件夹"
    static let visits = "最近访问"
    static let updated = LibraryOrder.latest.rawValue
    static let overdue = ModificationWindow.stale.rawValue
    static let chapterChevron = "chevron.right"
    static let lessonNumberWidth: CGFloat = 26
    static let lessonDigits = 2
    static let introductionLines = 2

    static func bytes(_ value: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
    }
}

/// Revision and mount both matter when a share is reconnected in a different location or mode.
private struct HomeSource: Equatable {
    let id: UUID
    let revision: UUID
    let mode: AccessMode
    let root: URL

    init(_ shelf: Shelf) {
        id = shelf.id
        revision = shelf.library.revision
        mode = shelf.mode
        root = shelf.library.root
    }
}

struct LibraryHome: View {
    @Environment(\.paperStyle) private var paperStyle
    private var plain: Bool { paperStyle == .plain }
    @ObservedObject var model: Workspace
    let shelf: Shelf
    @UIState private var data: LibraryHomeData?
    @UIState private var expanded: Expanded?
    @UIState private var allFolders = false
    private enum Expanded { case pinned, stale }

    private struct Input: Equatable {
        let source: HomeSource
        let visits: [RecentVisit]
        let pins: [EntryKey]
        let folderPins: [Scope]
    }

    var body: some View {
        let input = Input(source: HomeSource(shelf), visits: model.recentVisits, pins: model.pinnedDocuments,
                          folderPins: model.local.pinned ?? [])
        Group {
            if let data, shelf.mode == .example, !data.guide.isEmpty {
                guide(data.guide)
            } else if let data {
                page(data)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: input) {
            let shelf = shelf
            let task = Task.detached(priority: .userInitiated) {
                LibraryHomeData(shelf: shelf, visits: input.visits, pins: input.pins, folderPins: input.folderPins)
            }
            let result = await task.value
            guard !Task.isCancelled else { return }
            data = result
            if (expanded == .pinned && result.pinned.isEmpty) || (expanded == .stale && result.stale.isEmpty) {
                expanded = nil
            }
        }
        .onChange(of: input.source) { _, _ in
            data = nil
            expanded = nil
            allFolders = false
        }
    }

    private func guide(_ chapters: [LibraryHomeData.Chapter]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HomeLayout.sectionGap) {
                ForEach(chapters) { chapter in
                    let folder = chapter.folder
                    let profile = folder.profile ?? FolderProfile()
                    if chapter.id != chapters.first?.id { Divider() }
                    VStack(alignment: .leading, spacing: HomeLayout.rowGap) {
                        Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
                            HStack(spacing: BrowserLayout.gap) {
                                Image(systemName: profile.icon.rawValue)
                                    .frame(width: HomeLayout.lessonNumberWidth)
                                    .foregroundStyle(profile.color.ink)
                                Text(verbatim: folder.name)
                                    .font(plain ? .system(size: HomeLayout.plainHeading, weight: .semibold) : .headline)
                                Image(systemName: HomeLayout.chapterChevron)
                                    .font(.caption).foregroundStyle(Ink.secondary)
                            }.contentShape(Rectangle())
                        }.help(profile.summary)
                        ForEach(chapter.lessons) { lesson in
                            HomeDocumentRow(model: model, entry: lesson.entry, lesson: lesson)
                        }
                    }
                }
            }
            .padding(.horizontal, plain ? BrowserPageLayout.plainHomeInset : BrowserLayout.inset)
            .padding(.vertical, HomeLayout.sectionGap)
        }.buttonStyle(.plain)
    }

    private func page(_ data: LibraryHomeData) -> some View {
        GeometryReader { geometry in
            let inset = plain ? BrowserPageLayout.plainHomeInset : BrowserLayout.inset
            let wide = geometry.size.width >= HomeLayout.columnThreshold
            let spacing = plain ? HomeLayout.plainSectionGap : HomeLayout.sectionGap
            let columns = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: HomeLayout.columnGap))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: expanded == nil ? spacing : HomeLayout.rowGap) {
                    if let expanded {
                        let pinned = expanded == .pinned
                        let rows = pinned ? data.pinned : data.stale
                        heading(pinned ? HomeLayout.pinned : HomeLayout.overdue, count: rows.count,
                                link: "返回首页") { self.expanded = nil }
                        ForEach(rows) { entry in
                            HomeDocumentRow(model: model, entry: entry)
                                .overlay(alignment: .bottom) { Divider() }
                        }
                    } else {
                        if !plain {
                            statistics(data, wide: wide)
                            Divider()
                        }
                        if shelf.library.documents.isEmpty {
                            empty
                        } else {
                            columns {
                                if plain { latest(data) }
                                if !plain || !data.recent.isEmpty { reading(data.recent) }
                                if !plain { pinned(data) }
                            }
                        }
                        if !shelf.library.folders.isEmpty {
                            Divider()
                            frequentFolders(data.folders)
                        }
                        if !shelf.library.documents.isEmpty {
                            if !plain || !data.pinned.isEmpty || !data.stale.isEmpty {
                                Divider()
                                columns {
                                    if !plain { latest(data) }
                                    else if !data.pinned.isEmpty { pinned(data) }
                                    if !plain || !data.stale.isEmpty {
                                        documents(HomeLayout.overdue, rows: data.stale, empty: "暂无需要复查的旧文档。",
                                                  link: data.stale.count > BrowserLayout.homeLinks ? "查看全部" : nil) {
                                            expanded = .stale
                                        }
                                    }
                                }
                            }
                            if plain {
                                Divider()
                                statistics(data, wide: wide)
                            }
                        }
                    }
                }
                .padding(.horizontal, inset)
                .padding(.vertical, plain ? spacing : inset)
            }
            .id(expanded)
        }
        .buttonStyle(.plain)
    }

    private func latest(_ data: LibraryHomeData) -> some View {
        documents(HomeLayout.updated, rows: data.latest, empty: "", link: "文档列表",
                  showCount: false) { model.showContents() }
    }

    private func pinned(_ data: LibraryHomeData) -> some View {
        documents(HomeLayout.pinned, rows: data.pinned, empty: "在文档菜单中置顶，方便下次打开。",
                  link: data.pinned.count > BrowserLayout.homeLinks ? "查看全部" : nil) {
            expanded = .pinned
        }
    }

    private func statistics(_ data: LibraryHomeData, wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: HomeLayout.sectionGap))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: BrowserLayout.gap))
        return layout {
            if !plain || data.unfiledCount > .zero {
                HStack(spacing: HomeLayout.sectionGap) {
                    if !plain {
                        Label("共 \(shelf.library.folders.count) 个文件夹", systemImage: "folder").help("包含所有层级")
                    }
                    Button { model.showUnfiled() } label: {
                        Label("待整理 · \(data.unfiledCount) 篇未归档", systemImage: "tray")
                    }.foregroundStyle(data.unfiledCount > .zero ? Ink.accent : Ink.secondary)
                        .disabled(data.unfiledCount == .zero).help("查看本库根目录中的文档")
                }
            }
            if !plain {
                Button { model.panel = .health(shelf) } label: {
                    Label("健康检查", systemImage: "checklist")
                }.help("检查链接、目录、重复资料和文档维护情况")
                Button { model.panel = .backup(shelf) } label: {
                    Label(BackupLayout.title, systemImage: BackupLayout.icon)
                }.help(BackupLayout.help).disabled(model.inProgress)
            }
            if wide { Spacer(minLength: 0) }
            HomeUsage(shelf: shelf) { model.panel = .usage(shelf.library) }
        }.font(.callout).foregroundStyle(Ink.secondary)
    }

    @ViewBuilder private var empty: some View {
        if plain {
            VStack(alignment: .leading, spacing: HomeLayout.emptyGap) {
                Text("还没有文档").font(.system(size: HomeLayout.emptyTitle, weight: .medium))
                Text(shelf.mode.writable ? HomeLayout.emptyHint : HomeLayout.readOnlyHint)
                    .font(.body).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: BrowserLayout.gap) {
                    if shelf.mode.writable { StartWritingActions(model: model) }
                    if !shelf.library.folders.isEmpty {
                        Button("浏览目录") { model.showContents() }.foregroundStyle(Ink.accent)
                    }
                }.disabled(model.inProgress)
            }
            .padding(.vertical, HomeLayout.emptyTop)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(spacing: BrowserLayout.gap) {
                BlankState(symbol: "doc.text", title: "库中还没有文档",
                           detail: shelf.mode.writable ? "导入资料或新建笔记后，最近更新会出现在这里。" : "当前知识库为只读。")
                HStack {
                    if !shelf.library.folders.isEmpty { Button("浏览目录") { model.showContents() } }
                    if shelf.mode.writable { StartWritingActions(model: model) }
                }.buttonStyle(.bordered).disabled(model.inProgress)
            }.frame(maxWidth: .infinity)
        }
    }

    private func reading(_ rows: [VisitedDocument]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.rowGap) {
            heading(HomeLayout.reading, link: "全部访问") { model.showRecent() }
            if rows.isEmpty {
                hint("打开文档后，可从这里继续阅读。")
            }
            ForEach(rows.prefix(BrowserLayout.homeLinks)) { item in
                HomeDocumentRow(model: model, entry: item.entry, visit: item.visit)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func documents(_ title: String, rows: [Entry], empty: String, link: String?,
                           showCount: Bool = true, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.rowGap) {
            heading(title, count: showCount ? rows.count : nil, link: link, action: action)
            if rows.isEmpty { hint(empty) }
            ForEach(rows.prefix(BrowserLayout.homeLinks)) { entry in
                HomeDocumentRow(model: model, entry: entry)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func frequentFolders(_ rows: [LibraryHomeData.FrequentFolder]) -> some View {
        let showRoot = rows.isEmpty
        let roots = model.indexes[shelf.id]?.branches[nil] ?? []
        let shortcuts = showRoot ? roots.prefix(HomeLayout.folderLimit).map {
            LibraryHomeData.FrequentFolder(folder: $0, pinned: false, count: 0)
        } : rows
        let link = showRoot ? "浏览目录" : (allFolders ? "收起" : "查看全部")
        return VStack(alignment: .leading, spacing: BrowserLayout.gap) {
            heading(showRoot ? HomeLayout.rootFolders : HomeLayout.folders,
                    link: showRoot || rows.count > HomeLayout.folderLimit ? link : nil) {
                if showRoot { model.showContents() } else { allFolders.toggle() }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: HomeLayout.folderWidth), alignment: .topLeading)],
                      spacing: BrowserLayout.gap) {
                ForEach(shortcuts.prefix(allFolders ? shortcuts.count : HomeLayout.folderLimit)) { item in
                    let folder = item.folder
                    let profile = folder.profile ?? FolderProfile()
                    let index = model.indexes[shelf.id]
                    let parent = index?.compactPath(to: folder.parentID) ?? ""
                    Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: BrowserLayout.gap) {
                            Image(systemName: profile.icon.rawValue).foregroundStyle(profile.color.ink)
                            VStack(alignment: .leading, spacing: HomeLayout.rowGap) {
                                Text(folder.name).fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: HomeLayout.rowGap) {
                                    if item.pinned { Image(systemName: "pin.fill").accessibilityLabel("已置顶") }
                                    Text("\(index?.counts[folder.id] ?? 0) 篇")
                                    if !parent.isEmpty { Text("· " + parent).lineLimit(1).truncationMode(.head) }
                                }.font(.caption).foregroundStyle(Ink.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.help("直属文档在本机访问 \(item.count) 次 · 篇数含子目录")
                }
            }
        }
    }

    private func hint(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(Ink.secondary).padding(.top, BrowserLayout.gap)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func heading(_ title: String, count: Int? = nil, link: String?, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(plain ? .system(size: HomeLayout.plainHeading, weight: .semibold) : .headline)
            if let count { Text("\(count)").foregroundStyle(Ink.secondary).font(.callout.monospacedDigit()) }
            Spacer(minLength: 0)
            if let link { Button(link, action: action).font(.callout).foregroundStyle(Ink.accent) }
        }.padding(.bottom, HomeLayout.rowGap)
    }
}

private struct HomeUsage: View {
    let shelf: Shelf
    let open: () -> Void
    @UIState private var summary: String?

    var body: some View {
        Button(action: open) {
            Label(summary ?? "核对用量…", systemImage: "internaldrive")
        }.help("查看正文、原件和清单用量")
        .task(id: HomeSource(shelf)) {
            summary = nil
            let library = shelf.library
            let task = Task.detached(priority: .utility) { try LibraryStore.usage(of: library).contentBytes }
            do {
                let bytes = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                 onCancel: { task.cancel() })
                guard !Task.isCancelled else { return }
                summary = "\(HomeLayout.bytes(bytes)) / \(HomeLayout.bytes(Policy.maxLibrary))"
            } catch {
                if !Task.isCancelled { summary = "用量暂不可用" }
            }
        }
    }
}

private struct HomeDocumentRow: View {
    @Environment(\.paperStyle) private var paperStyle
    private var plain: Bool { paperStyle == .plain }
    @ObservedObject var model: Workspace
    let entry: Entry
    var visit: RecentVisit?
    var lesson: LibraryHomeData.Lesson?
    var global = false
    @UIState private var hovering = false

    private var pinned: Bool { model.pinnedDocuments.contains(entry.id) }
    private var location: String {
        let path = model.indexes[entry.library.id]?.compactPath(to: entry.doc.folderID) ?? ""
        if global { return path.isEmpty ? entry.libraryName : entry.libraryName + " / " + path }
        let date = (visit?.date ?? entry.doc.modified).formatted(date: .abbreviated, time: .omitted)
        return date + " · " + (path.isEmpty ? LibraryKind.root.rawValue : path)
    }

    var body: some View {
        HStack(spacing: HomeLayout.rowGap) {
            Button { model.openRecent(entry.id) } label: {
                HStack(spacing: BrowserLayout.gap) {
                    if let lesson {
                        Text(lesson.number.formatted(.number.precision(.integerLength(HomeLayout.lessonDigits))))
                            .font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                            .frame(width: HomeLayout.lessonNumberWidth)
                    } else if global {
                        Image(systemName: pinned ? "pin.fill" : "doc.text")
                            .font(.system(size: HomeLayout.iconSize))
                            .foregroundStyle(pinned ? Ink.accent : Ink.secondary)
                            .frame(width: BrowserLayout.iconWidth)
                    }
                    VStack(alignment: .leading, spacing: HomeLayout.rowGap) {
                        Text(entry.doc.title)
                            .font(plain ? .system(size: HomeLayout.plainDocument, weight: .medium) : .body.weight(.medium))
                            .foregroundStyle(hovering ? Ink.accent : Ink.primary)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                        if let lesson {
                            Text(verbatim: lesson.introduction).font(.callout).foregroundStyle(Ink.secondary)
                                .lineLimit(HomeLayout.introductionLines).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(location).font(.caption).foregroundStyle(Ink.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if global, let visit {
                        VStack(alignment: .trailing, spacing: HomeLayout.rowGap) {
                            Text(visit.date.formatted(date: .abbreviated, time: .shortened))
                            Text("访问 \(visit.count) 次")
                        }.font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                    }
                }.padding(.vertical, plain ? HomeLayout.plainDetailGap : HomeLayout.detailGap).contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hovering = $0 }
            Menu { actions } label: {
                Image(systemName: "ellipsis").frame(width: BrowserLayout.menuWidth)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(entry.doc.title + "操作")
        }
        .contextMenu { actions }
    }

    private var actions: some View {
        EntryActions(model: model, entry: entry, fromHome: true, hasVisit: visit != nil)
    }
}

struct RecentDocuments: View {
    @Environment(\.paperStyle) private var paperStyle
    private var plain: Bool { paperStyle == .plain }
    private typealias Layout = BrowserPageLayout
    private var inset: CGFloat { plain ? Layout.plainHomeInset : BrowserLayout.inset }
    @ObservedObject var model: Workspace
    @UIState private var clearing: ClearRequest?
    @UIState private var rows: [VisitedDocument]?

    private struct Input: Equatable {
        let sources: [HomeSource]
        let visits: [RecentVisit]
    }

    // Freeze the selected scope. Losing a mount while confirming must never broaden a clear.
    private struct ClearRequest {
        let id: UUID?
        let name: String
        let count: Int
    }

    var body: some View {
        let input = Input(sources: model.shelves.map(HomeSource.init), visits: model.recentVisits)
        let libraryID = model.recentLibraryID
        let scope = model.shelves.first { $0.id == libraryID }
        let keys = Set(input.visits.lazy.map(\.key).filter { libraryID == nil || $0.library == libraryID })
        let visible = (rows ?? []).filter { keys.contains($0.id) }
        let count = keys.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: BrowserLayout.gap) {
                VStack(alignment: .leading, spacing: HomeLayout.detailGap) {
                    Text(HomeLayout.visits).font(.system(size: plain ? Layout.plainTitleSize : Layout.titleSize, weight: .semibold))
                    Text(summary(count: count, shown: visible.count)).font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: 0)
                Picker("知识库", selection: $model.recentLibraryID) {
                    Text("所有知识库").tag(UUID?.none)
                    ForEach(model.shelves) { shelf in Text(shelf.displayName).tag(Optional(shelf.id)) }
                }.labelsHidden().pickerStyle(.menu).frame(maxWidth: HomeLayout.scopeWidth)
                Button("清除记录…") {
                    clearing = ClearRequest(id: libraryID, name: scope?.displayName ?? "所有知识库", count: count)
                }.disabled(count == 0)
                .confirmationDialog("清除「\(clearing?.name ?? "")」的访问记录？",
                                    isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                                    titleVisibility: .visible, presenting: clearing) { request in
                    Button("清除记录", role: .destructive) { model.clearVisits(libraryID: request.id) }
                    Button("取消", role: .cancel) {}
                } message: { request in
                    Text("将移除本机 \(request.count) 条访问记录，包括暂不可用的文档。文档、置顶、收藏和阅读位置均保留。")
                }
            }.padding(.horizontal, inset).padding(.top, plain ? Layout.plainTop : Layout.top)
                .padding(.bottom, plain ? Layout.plainBottom : Layout.bottom)
            Divider().padding(.horizontal, plain ? inset : .zero)
            if rows == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                BlankState(symbol: "clock", title: count == 0 ? "还没有访问记录" : "文档暂不可用",
                           detail: count == 0 ? "打开过的文档会按上次访问时间排列。" : "对应的知识库未连接或文档已移除。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visible) { item in
                            HomeDocumentRow(model: model, entry: item.entry, visit: item.visit, global: true)
                                .padding(.vertical, HomeLayout.rowGap)
                            Divider()
                        }
                    }.padding(.horizontal, inset)
                }.id(libraryID)
            }
        }.background(Ink.sheet)
        .task(id: input) {
            let shelves = model.shelves
            let task = Task.detached(priority: .userInitiated) {
                VisitedDocument.resolve(input.visits, in: shelves)
            }
            let result = await task.value
            if !Task.isCancelled { rows = result }
        }
        .onChange(of: input.sources) { _, sources in
            rows = nil
            clearing = nil
            if let libraryID, !sources.contains(where: { $0.id == libraryID }) {
                model.recentLibraryID = nil
            }
        }
    }

    private func summary(count: Int, shown: Int) -> String {
        guard rows != nil else { return "正在读取本机记录…" }
        let hidden = count - shown
        return hidden > 0 ? "本机 \(shown) 篇　·　另有 \(hidden) 篇暂不可用" : "本机 \(shown) 篇　·　按上次访问排序"
    }
}
