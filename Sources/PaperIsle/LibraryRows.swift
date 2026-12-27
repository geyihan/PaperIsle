import SwiftUI
import IsleCore
import IsleStorage

struct DirectoryLine: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folder: LibraryFolder
    @UIState private var targeted = false
    @UIState private var hover = false
    private var count: Int { model.indexes[shelf.id]?.counts[folder.id] ?? 0 }

    var body: some View {
        let icon = model.browserIcon(in: shelf, folder: folder, defaultFolder: FolderPageLayout.folderIcon,
                                     defaultTint: Ink.accent.opacity(BrowserLayout.directoryIconOpacity))
        HStack(spacing: BrowserLayout.gap) {
            Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
                HStack(spacing: BrowserLayout.gap) {
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Ink.secondary)
                        .frame(width: BrowserLayout.checkWidth)
                    BrowserPlaceIcon(display: icon, showDefault: true).font(.system(size: BrowserLayout.directoryIconSize))
                        .frame(width: BrowserLayout.iconWidth)
                    Text(folder.name).font(.body.weight(.medium)).lineLimit(1)
                    if let profile = folder.profile, !profile.summary.isEmpty {
                        Text(profile.summary).font(.callout).lineLimit(1).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    if targeted && shelf.mode.writable {
                        MCPDestinationNotice(library: shelf.library, folderID: folder.id, dropTarget: true)
                    } else {
                        Text("\(count) 篇").font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                    }
                }.contentShape(Rectangle()).frame(height: BrowserLayout.folderHeight)
            }.buttonStyle(.plain)
            .draggable(DocumentTransfer(libraryID: shelf.id, revision: shelf.library.revision, ids: [], folderID: folder.id)) {
                Label { Text(verbatim: folder.name) } icon: { BrowserPlaceIcon(display: icon, showDefault: true) }
                    .padding(FolderPageLayout.inline).background(.regularMaterial)
            }.help("拖到同级行上半部或下半部排序，拖到左栏目录可移动到其中。手动顺序需纸屿 0.5。")
            Menu { FolderActions(model: model, shelf: shelf, folderID: folder.id) } label: {
                Image(systemName: "ellipsis").frame(width: BrowserLayout.menuWidth)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(folder.name + "操作")
        }.padding(.horizontal, BrowserLayout.inset)
            .background(targeted ? Ink.selected : (hover ? Ink.chrome : Ink.sheet))
            .overlay(alignment: .bottom) { Divider().padding(.leading, BrowserLayout.inset) }
            .onHover { hover = $0 }
            .contextMenu { FolderActions(model: model, shelf: shelf, folderID: folder.id) }
            .dropDestination(for: DocumentTransfer.self) { items, point in
                model.folderDrop(items, on: shelf, target: folder, y: point.y)
            } isTargeted: { targeted = $0 }
    }
}

struct CatalogueRow: View {
    @ObservedObject var model: Workspace
    @Environment(\.paperStyle) private var paperStyle
    let entry: Entry
    let select: () -> Void
    @UIState private var hover = false
    @UIState private var targeted = false
    private var checked: Bool { model.checked.contains(entry.id) }
    private var favorite: Bool { model.local.favorites.contains(entry.id) }
    private var note: Bool { entry.doc.sources.isEmpty }
    private var isPDF: Bool { LibraryKind.pdf.accepts(entry.doc) }
    private var symbol: String {
        if note { return "note.text" }
        if entry.doc.sources.count == 1, let source = entry.doc.sources.first { return source.attachmentKind.symbol }
        return isPDF ? "doc.richtext" : "doc.text"
    }
    private var label: String {
        if note { return "笔记" }
        if entry.doc.sources.count > 1 { return "\(entry.doc.sources.count) 份资料" }
        return isPDF ? "PDF" : (entry.doc.sources.first?.name as NSString?)?.pathExtension.uppercased() ?? "资料"
    }

    private var detail: String {
        var parts = [String]()
        if model.scope.libraryID != entry.library.id { parts.append(entry.libraryName) }
        if let id = entry.doc.folderID, id != model.currentFolderID {
            parts.append(model.indexes[entry.library.id]?.compactPath(to: id) ?? "")
        }
        if !entry.doc.tags.isEmpty { parts.append(entry.doc.tags.map { "#" + $0 }.joined(separator: "  ")) }
        return parts.isEmpty ? entry.excerpt(for: "") : parts.joined(separator: "   ·   ")
    }

    private var transfer: DocumentTransfer {
        let ids = checked ? Set(model.checked.map(\.document)) : [entry.doc.id]
        return DocumentTransfer(libraryID: entry.library.id, revision: entry.library.revision, ids: ids)
    }

    var body: some View {
        HStack(spacing: BrowserLayout.gap) {
            Button(action: select) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? Ink.accent : Ink.secondary.opacity(0.65))
                    .frame(width: BrowserLayout.checkWidth, height: BrowserLayout.folderHeight)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel((checked ? "取消选择 " : "选择 ") + entry.doc.title)
            Button {
                if !model.checked.isEmpty || NSEvent.modifierFlags.contains(.command) { select() }
                else { model.choose(entry.id) }
            } label: {
                rowContents
            }.buttonStyle(.plain).draggable(transfer) {
                Label(checked ? "\(model.checked.count) 篇文档" : entry.doc.title, systemImage: "doc.text")
                    .lineLimit(1).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
            }
            Menu { EntryActions(model: model, entry: entry) } label: {
                Image(systemName: "ellipsis").frame(width: BrowserLayout.menuWidth)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(entry.doc.title + "操作")
        }.frame(height: BrowserLayout.rowHeight)
            .padding(.horizontal, BrowserLayout.inset)
            .background(checked || targeted ? Ink.selected : (hover ? Ink.chrome : Ink.sheet))
            .dropDestination(for: DocumentTransfer.self) { items, point in
                model.documentDrop(items, by: entry, after: point.y >= BrowserLayout.rowHeight / 2)
            } isTargeted: { targeted = $0 }
            .overlay(alignment: .bottom) { Divider().padding(.leading, BrowserLayout.inset) }
            .onHover { hover = $0 }.contextMenu { EntryActions(model: model, entry: entry) }
    }

    private var rowContents: some View {
        HStack(spacing: BrowserLayout.gap) {
            Image(systemName: symbol)
                .font(.system(size: 17)).foregroundStyle(checked ? Ink.accent : Ink.secondary)
                .frame(width: BrowserLayout.iconWidth)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.doc.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        .foregroundStyle(checked && paperStyle == .plain ? Ink.accent : Ink.primary)
                    if model.pinnedDocuments.contains(entry.id) {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Ink.accent)
                    }
                    if favorite { Image(systemName: "bookmark.fill").font(.caption2).foregroundStyle(Ink.accent) }
                }
                SearchPreview(hit: model.searchHit(for: entry.id), library: model.searchPath(for: entry),
                              fallback: detail).font(.system(size: 12)).foregroundStyle(Ink.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(label).font(.callout).lineLimit(1).foregroundStyle(Ink.secondary)
                .frame(width: BrowserLayout.kindWidth, alignment: .leading)
            Text(entry.doc.modified.formatted(Desktop.dateFormat)).font(.callout.monospacedDigit())
                .foregroundStyle(Ink.secondary).frame(width: BrowserLayout.dateWidth, alignment: .leading)
        }.frame(height: BrowserLayout.rowHeight).contentShape(Rectangle())
    }

}

/// Home and history can contain items outside the current search results.
struct EntryActions: View {
    @ObservedObject var model: Workspace
    let entry: Entry
    var fromHome = false
    var hasVisit = false
    var preview: FolderPreview? = nil

    var body: some View {
        let favorite = model.local.favorites.contains(entry.id)
        Button("打开阅读") {
            if fromHome && model.showingHome { model.readFolderArticle(entry, preview: preview) }
            else if fromHome { model.openRecent(entry.id) }
            else { model.choose(entry.id) }
        }
        Button(SemanticUI.similar) { model.beginSimilarity(entry, preview: preview) }
            .disabled(model.panel != nil || model.activeEditorID != nil || !SemanticScopeStamp.ready(model))
        Button(ReferencePolicy.open) {
            if let preview, model.folderArticle(entry, preview: preview) == nil {
                model.notify(ReferencePolicy.unavailable)
            } else { model.openReference(entry) }
        }
        Button("打开所在目录") { model.openFolder(.place(entry.library.id, entry.doc.folderID)) }
        if entry.mode.writable {
            Button(model.editor(for: entry.id) == nil ? "在标签中编辑" : "切换到编辑标签") {
                if fromHome && model.showingHome { model.openFolderTab(entry, preview: preview) }
                else { model.edit(entry) }
            }
        }
        Divider()
        if entry.doc.sources.contains(where: \.supportsRecognition) {
            Button(OCRLayout.menu) { model.panel = .recognition(.document(entry.id)) }
                .disabled(model.inProgress)
        }
        Button(PlanPolicy.planSelection) { model.planDocument(entry) }.disabled(model.inProgress)
        if model.omniEnabled { Button(TaskLinkPolicy.menu) { model.showTaskLinks(entry) }.disabled(model.inProgress) }
        Button("属性与双向链接…") { model.panel = .relations(entry) }
        if entry.mode != .example { Button("版本历史…") { model.panel = .history(entry) } }
        Divider()
        if !entry.library.folders.isEmpty {
            Button("添加快捷方式…") { model.panel = .shortcut(entry) }
        }
        DocumentPinButton(model: model, key: entry.id)
        Button("存为模板…") { model.panel = .templates(entry) }
        Button(favorite ? "取消收藏" : "收藏") { model.toggleStar(entry.id) }
        Divider()
        Button("复制文档链接") { FilePanels.copy(entry.id.link); model.notify("已复制文档链接") }
        Button(PortableMarkdownUI.menu) { model.exportPortableMarkdown(entry, preview: preview) }
            .help(PortableMarkdownUI.hint).disabled(model.inProgress || entry.doc.body.clean.isEmpty)
        Button("分享文档…") { model.panel = .export(entry.library, selected: entry.doc.id) }
        if entry.mode.writable {
            Divider()
            Button("移动到文件夹…") { model.panel = .organize(entry.library, .moveDocuments([entry.doc.id])) }
            Button("添加标签…") { model.panel = .organize(entry.library, .addTags([entry.doc.id])) }
            Button("移除标签…") { model.panel = .organize(entry.library, .removeTags([entry.doc.id])) }
                .disabled(entry.doc.tags.isEmpty)
        }
        if hasVisit {
            Divider()
            Button("从最近访问中移除") { model.forgetVisit(entry.id) }
        }
        if entry.mode.writable {
            Divider()
            Button("移除文档…", role: .destructive) { model.removal = entry }
        }
    }
}
