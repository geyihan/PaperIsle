import SwiftUI
import IsleCore

struct FolderActions: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folderID: UUID?

    var body: some View {
        let library = shelf.library
        PlaceIconButton(model: model, target: .place(.place(shelf.id, folderID)))
        Divider()
        Button(OCRLayout.menu) { model.panel = .recognition(.place(shelf.id, folderID)) }
            .disabled(model.inProgress)
        Button("文档看板…") { model.panel = .board(shelf, folderID) }
            .disabled(model.inProgress)
        if library.markdownNative && folderID == nil {
            if let issue = model.markdownNotices[library.id] {
                Label(issue, systemImage: "exclamationmark.triangle")
            }
            Button(MarkdownWatchPolicy.retryNow) { model.markdownMonitor.signal(library.id) }
                .disabled(model.inProgress)
            Button(MarkdownWatchPolicy.download) {
                Task { await model.downloadMarkdown(shelf.mount) }
            }.disabled(model.inProgress)
        }
        if let folderID, let folder = model.indexes[shelf.id]?.byID[folderID] {
            let key = Scope.folder(shelf.id, folderID)
            Button(model.local.pinned?.contains(key) == true ? "取消置顶" : "置顶到侧栏") { model.togglePin(key) }
            Button("复制目录路径") {
                FilePanels.copy(shelf.displayName + " / " + library.folderPath(folderID))
                model.notify("已复制目录路径")
            }
            if shelf.mode.writable {
                Button("编辑文件夹首页…") { model.panel = .folderInfo(library, folder) }
            }
            Divider()
        }
        if shelf.mode.writable {
            PublicationButton(model: model, shelf: shelf, folderID: folderID)
            Button("同步访达文件夹…") { model.panel = .folderSync(library, folderID) }
            Button("新建子文件夹…") { model.panel = .organize(library, .create(parentID: folderID)) }
            if let folderID {
                Button("重命名…") { model.panel = .organize(library, .renameFolder(folderID)) }
                Button("移动文件夹…") { model.panel = .organize(library, .moveFolder(folderID)) }
            } else {
                Button("重命名知识库…") { model.panel = .organize(library, .renameLibrary) }
                Button(library.markdownNative ? MigrationUI.rollbackMenu : MigrationUI.migrateMenu) {
                    model.panel = .migration(library)
                }
                .disabled(!model.canSwitchEditor)
                if !library.pendingIdentities.isEmpty {
                    Menu(LibraryLayoutPrompt.identityMenu) {
                        ForEach(library.pendingIdentities.keys.sorted { library.pendingIdentities[$0, default: ""] < library.pendingIdentities[$1, default: ""] }, id: \.self) { id in
                            Button(library.pendingIdentities[id, default: ""]) {
                                Task {
                                    do { try await model.confirmMarkdownIdentity(id, in: library) }
                                    catch { model.report(error) }
                                }
                            }
                        }
                    }
                    .disabled(!model.canSwitchEditor || model.inProgress)
                }
                if !library.missingReferences.isEmpty {
                    Label(LibraryLayoutPrompt.unresolved, systemImage: "exclamationmark.triangle")
                }
                if !library.hierarchical {
                    Button(LibraryLayoutPrompt.upgradeMenu) {
                        Task {
                            do { try await model.upgradeLayout(in: library) }
                            catch { model.report(error) }
                        }
                    }
                    .disabled(!model.canSwitchEditor)
                }
            }
            Divider()
        }
        if let folderID {
            Button("分享文件夹…") { model.shareFolder(library, folderID: folderID) }
            if shelf.mode.writable, let folder = model.indexes[shelf.id]?.byID[folderID] {
                Button("移入回收站…", role: .destructive) { model.panel = .trashFolder(library, folder) }
            }
        } else {
            if shelf.mode == .readOnly {
                Button("查看订阅更新…") { model.panel = .subscription(shelf) }
            }
            Button("导出知识库副本…") { model.panel = .export(library) }
            Button("管理标签…") { model.panel = .tags(shelf) }
            Button("健康检查…") { model.panel = .health(shelf) }
            Button("重复资料…") { model.panel = .duplicates(shelf) }
            Button(BackupLayout.menu) { model.panel = .backup(shelf) }.disabled(model.inProgress)
            Button("校验库文件…") { model.panel = .audit(shelf) }
            Button("知识库用量…") { model.panel = .usage(library) }
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([library.root]) }
            Button("管理知识库…") { model.showPreferences(.libraries) }
        }
    }
}

struct LibraryBranch: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf

    var body: some View {
        if let index = model.indexes[shelf.id] {
            BranchRow(model: model, shelf: shelf, line: nil, canExpand: !shelf.library.folders.isEmpty)
            let rows = index.visible(in: shelf.id, expanded: model.expanded)
            if !rows.isEmpty {
                LazyVStack(spacing: SidebarLayout.rowSpacing) {
                    ForEach(rows) { row in
                        BranchRow(model: model, shelf: shelf, line: row, canExpand: row.hasChildren)
                            .draggable(DocumentTransfer(libraryID: shelf.id, revision: shelf.library.revision, ids: [], folderID: row.id)) {
                                let icon = model.browserIcon(in: shelf, folder: row.folder, defaultTint: .primary)
                                Label { Text(verbatim: row.folder.name) } icon: {
                                    BrowserPlaceIcon(display: icon, fallbackSymbol: FolderIcon.folder.rawValue)
                                }.padding(FolderPageLayout.inline).background(.regularMaterial)
                            }
                    }
                }
            }
        }
    }
}

private struct BranchRow: View {
    @ObservedObject var model: Workspace
    @Environment(\.paperStyle) private var paperStyle
    let shelf: Shelf
    let line: FolderLine?
    let canExpand: Bool
    @UIState private var targeted = false
    @UIState private var hover = false

    private var key: Scope { .place(shelf.id, line?.id) }
    private var title: String { line?.folder.name ?? shelf.displayName }
    private var details: String {
        if let line {
            let path = model.indexes[shelf.id]?.compactPath(to: line.id) ?? line.folder.name
            return shelf.displayName + " / " + path + " · 第 \(line.level) 层"
        }
        return shelf.library.name + " · " + shelf.mode.label + "\n" + shelf.library.root.path
    }

    var body: some View {
        let selected = !model.showingPlannerHome && key == model.scope
        let profile = line?.folder.profile
        let baseSymbol = line == nil ? shelf.mode.placeSymbol : (profile?.icon ?? .folder).rawValue
        let icon = model.placeIcon(key, defaultSymbol: baseSymbol, defaultTint: profile?.color.ink ?? (selected ? Ink.accent : Ink.secondary))
        let emphasized = selected && paperStyle == .plain
        let detailInk = emphasized ? Ink.accent : Ink.secondary
        let expanded = model.expanded.contains(key)
        HStack(spacing: .zero) {
            if canExpand {
                Button {
                    if expanded { model.expanded.remove(key) } else { model.expanded.insert(key) }
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: SidebarLayout.disclosureIcon, weight: .semibold))
                        .frame(width: SidebarLayout.disclosureWidth, height: SidebarLayout.rowHeight)
                        .contentShape(Rectangle())
                }.accessibilityLabel((expanded ? "收起" : "展开") + title).foregroundStyle(detailInk)
            }
            Button { model.openFolder(key) } label: {
                HStack(spacing: 7) {
                    Image(systemName: icon.symbol).frame(width: 15).font(.system(size: 13))
                        .foregroundStyle(icon.tint)
                    Text(title).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(emphasized ? Ink.accent : Ink.primary)
                        .fontWeight(emphasized ? .semibold : .regular)
                    Spacer(minLength: 0)
                    if targeted && shelf.mode.writable {
                        MCPDestinationNotice(library: shelf.library, folderID: line?.id, dropTarget: true)
                    } else if !hover {
                        if line == nil, let changes = model.subscriptionCounts[shelf.id], changes > 0 {
                            Text("+\(changes)").font(.caption.monospacedDigit()).foregroundStyle(Ink.accent)
                                .help("订阅内容有变化")
                        } else if line == nil, let badge = shelf.badge {
                            Text(badge).font(.caption).foregroundStyle(detailInk).fixedSize()
                        } else {
                            Text("\(line?.count ?? shelf.library.documents.count)")
                                .font(.caption.monospacedDigit()).foregroundStyle(detailInk)
                        }
                    }
                }
                .padding(.leading, canExpand ? .zero : SidebarLayout.disclosureWidth)
                .frame(height: SidebarLayout.rowHeight).contentShape(Rectangle())
            }.accessibilityAddTraits(selected ? .isSelected : []).help(details)
            if hover && !targeted {
                Menu {
                    FolderActions(model: model, shelf: shelf, folderID: line?.id)
                } label: { Image(systemName: "ellipsis").navigationTarget() }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(title + "操作")
                    .accessibilityLabel(title + "操作")
            }
        }.buttonStyle(.plain)
            .padding(.leading, CGFloat(min(line?.level ?? 0, BrowserLayout.visibleLevels)) * BrowserLayout.indent)
            .padding(.trailing, SidebarLayout.inset)
            .background(targeted || selected ? Ink.selected : (hover ? Ink.wash : .clear), in: RoundedRectangle(cornerRadius: SidebarLayout.selectionRadius))
            .onHover { hover = $0 }
            .contextMenu { FolderActions(model: model, shelf: shelf, folderID: line?.id) }
            .dropDestination(for: DocumentTransfer.self) { items, _ in
                model.drop(items, on: shelf, folder: line?.id)
            } isTargeted: { targeted = $0 }
    }
}

struct TagSidebar: View {
    @ObservedObject var model: Workspace
    @UIState private var open = true
    @UIState private var query = ""
    private static let searchThreshold = 10

    var body: some View {
        let tags = model.scopedIndex?.tags ?? LibraryIndex.combineTags(model.shelves.compactMap { model.indexes[$0.id]?.tags })
        if !tags.isEmpty {
            HStack {
                Button { open.toggle() } label: {
                    HStack {
                        Text("标签").font(SidebarLayout.heading)
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                    }
                }.buttonStyle(.plain)
                Spacer()
                if let shelf = model.scopedShelf {
                    Button("管理") { model.panel = .tags(shelf) }
                        .buttonStyle(.plain).font(.caption).disabled(model.inProgress)
                        .help("管理当前知识库的所有标签").accessibilityLabel("管理标签")
                } else {
                    Menu {
                        ForEach(model.shelves) { shelf in
                            Button(shelf.displayName) { model.panel = .tags(shelf) }
                        }
                    } label: { Text("管理").font(.caption) }
                    .menuStyle(.borderlessButton).fixedSize().disabled(model.inProgress)
                    .help("选择要管理标签的知识库").accessibilityLabel("管理标签")
                }
                if model.filters.tag != nil { Button("清除") { model.filters.tag = nil }.buttonStyle(.plain).font(.caption) }
            }.frame(height: ControlLayout.height).padding(.horizontal, SidebarLayout.inset)
                .padding(.top, SidebarLayout.sectionGap).foregroundStyle(Ink.secondary)
            if open {
                if tags.count > Self.searchThreshold {
                    TextField("查找标签", text: $query).textFieldStyle(.roundedBorder)
                        .onChange(of: query) { _, value in if value.count > Policy.maxTagName { query = String(value.prefix(Policy.maxTagName)) } }
                }
                LazyVStack(spacing: SidebarLayout.rowSpacing) {
                    ForEach(tags.filter { tags.count <= Self.searchThreshold || query.clean.isEmpty || $0.name.localizedCaseInsensitiveContains(query.clean) }) { item in
                        let active = !model.showingPlannerHome && model.filters.tag == item.name
                        Button { model.chooseTag(item.name) } label: {
                            SidebarLabel(title: item.name, symbol: "number", active: active, count: item.count)
                        }.buttonStyle(.plain).help("在当前范围筛选，数字为库内总篇数")
                            .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
        }
    }
}
