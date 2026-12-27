import SwiftUI
import IsleCore

private typealias Style = FolderPageLayout
private typealias Labels = FolderBrowsePolicy

private struct FolderSurface: ViewModifier {
    let mode: FolderViewMode
    let height: CGFloat
    let targeted: Bool
    @UIState private var hover = false

    func body(content: Content) -> some View {
        let cards = mode == .cards
        let shape = RoundedRectangle(cornerRadius: cards ? Style.corner : .zero, style: .continuous)
        content
            .padding(.horizontal, cards ? Style.inset : Style.inline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background {
                shape.fill(targeted ? Ink.selected : (hover ? Ink.wash : Ink.sheet))
                    .shadow(color: .black.opacity(cards ? Style.shadow : .zero), radius: Style.blur, y: Style.drop)
            }
            .overlay {
                if cards || targeted {
                    shape.strokeBorder(targeted || hover ? Ink.accent : Ink.edge,
                                       lineWidth: targeted ? Style.selectedRule : Style.rule)
                }
            }
            .overlay(alignment: .bottom) { if !cards { Divider() } }
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

private enum FolderGlyphLayout {
    static let width: CGFloat = 48
    static let height: CGFloat = 40
    static let paperWidth: CGFloat = 42
    static let paperHeight: CGFloat = 31
    static let frontHeight: CGFloat = 28
    static let radius: CGFloat = 5
    static let markSize: CGFloat = 14
    static let outlineOpacity = 0.18
    static let highlight = 0.28
    static let compact: CGFloat = 22
}

private struct FolderGlyph: View {
    private typealias Size = FolderGlyphLayout
    let display: PlaceIconDisplay
    let mode: FolderViewMode

    var body: some View {
        let marked = display.hasCustomSymbol || display.symbol != FolderIcon.folder.rawValue
        if mode == .list {
            Image(systemName: marked ? display.symbol : Style.folderIcon)
                .font(.title2).foregroundStyle(display.tint).frame(width: Size.compact)
        } else {
            ZStack(alignment: .bottom) {
                Image(systemName: Style.folderIcon).resizable().foregroundStyle(display.tint)
                    .frame(width: Size.width, height: Size.height)
                RoundedRectangle(cornerRadius: Size.radius).fill(.white)
                    .frame(width: Size.paperWidth, height: Size.paperHeight)
                RoundedRectangle(cornerRadius: Size.radius)
                    .fill(display.fill)
                    .overlay {
                        RoundedRectangle(cornerRadius: Size.radius)
                            .fill(LinearGradient(colors: [.white.opacity(Size.highlight), .clear],
                                                 startPoint: .top, endPoint: .bottom))
                    }
                    .overlay {
                        if display.hasCustomTint {
                            RoundedRectangle(cornerRadius: Size.radius)
                                .strokeBorder(display.mark.opacity(Size.outlineOpacity), lineWidth: Style.rule)
                        }
                        if marked {
                            Image(systemName: display.symbol).foregroundStyle(display.mark)
                                .font(.system(size: Size.markSize, weight: .medium))
                        }
                    }
                    .frame(width: Size.width, height: Size.frontHeight)
            }
        }
    }
}

struct FolderTile: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folder: LibraryFolder
    let mode: FolderViewMode
    let children: Int
    let count: Int
    var expanded = false
    var disclosure: (() -> Void)?
    @UIState private var targeted = false

    var body: some View {
        let height = mode == .cards ? Style.tileHeight : Style.listHeight
        let detail = Labels.folderDetail(children: children, direct: count)
        let icon = model.browserIcon(in: shelf, folder: folder)
        Button { model.openFolder(.folder(shelf.id, folder.id)) } label: {
            HStack(spacing: Style.gap) {
                FolderGlyph(display: icon, mode: mode).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Style.small) {
                    Text(verbatim: folder.name).font(.system(size: Style.name, weight: .semibold))
                        .lineLimit(Style.single).truncationMode(.middle).foregroundStyle(Ink.primary)
                    if targeted && shelf.mode.writable {
                        MCPDestinationNotice(library: shelf.library, folderID: folder.id, dropTarget: true)
                    } else {
                        Text(detail).font(.system(size: Style.secondary)).lineLimit(Style.single).foregroundStyle(Ink.secondary)
                    }
                }
                Spacer(minLength: .zero)
                if disclosure == nil {
                    Image(systemName: Style.nextIcon).font(.caption).foregroundStyle(Ink.secondary)
                } else {
                    Color.clear.frame(width: Style.actionSize, height: Style.actionSize)
                }
            }
            .modifier(FolderSurface(mode: mode, height: height, targeted: targeted || expanded))
        }
        .buttonStyle(.plain).help([Labels.openFolder, folder.name, detail].joined(separator: Labels.separator))
        .overlay(alignment: .trailing) {
            if let disclosure {
                let label = [expanded ? Labels.collapse : Labels.expand, folder.name].joined(separator: Labels.separator)
                Button(action: disclosure) {
                    Image(systemName: expanded ? Style.collapseIcon : Style.expandIcon)
                        .font(.system(size: Style.secondary, weight: .semibold))
                        .foregroundStyle(expanded ? Ink.accent : Ink.secondary)
                        .frame(width: Style.actionSize, height: Style.actionSize)
                        .background(expanded ? Ink.sheet : Ink.wash, in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(Text(verbatim: label)).help(label)
                .padding(.trailing, mode == .cards ? Style.inset : Style.inline)
            }
        }
        .contextMenu { FolderActions(model: model, shelf: shelf, folderID: folder.id) }
        .draggable(DocumentTransfer(libraryID: shelf.id, revision: shelf.library.revision, ids: [], folderID: folder.id)) {
            Label { Text(verbatim: folder.name) } icon: { BrowserPlaceIcon(display: icon, showDefault: true) }
        }
        .dropDestination(for: DocumentTransfer.self) { items, point in
            model.folderDrop(items, on: shelf, target: folder, y: point.y, height: height)
        } isTargeted: { targeted = $0 && shelf.mode.writable }
    }
}

struct FolderArticle: View {
    @ObservedObject var model: Workspace
    let entry: Entry
    let mode: FolderViewMode
    let preview: FolderPreview?
    let selection: FolderBatchSelection?
    let toggle: (Bool) -> Void
    @UIState private var targeted = false

    private var height: CGFloat { mode == .cards ? Style.articleHeight : Style.listHeight }
    private var checked: Bool { selection?.ids.contains(entry.doc.id) == true }
    private var transfer: DocumentTransfer {
        let ids = selection?.dragIDs(for: entry, from: preview) ?? [entry.doc.id]
        return DocumentTransfer(libraryID: entry.library.id, revision: entry.library.revision, ids: ids)
    }

    var body: some View {
        if entry.mode.writable {
            article.draggable(transfer) {
                let count = transfer.ids.count
                Label(count > Style.single ? FolderBatchUI.quantity(count) : entry.doc.title, systemImage: Style.articleIcon)
                    .lineLimit(Style.single).padding(Style.inline)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Style.corner))
            }
            .dropDestination(for: DocumentTransfer.self) { items, point in
                model.documentDrop(items, by: entry, after: point.y >= height * Style.midpoint)
            } isTargeted: { targeted = $0 }
        } else {
            article
        }
    }

    private var article: some View {
        let opened = model.editor(for: entry.id) != nil
        let action = entry.mode.writable ? Labels.edit : Labels.open
        let hint = selection == nil ? action : FolderBatchUI.selectHint
        return Button {
            let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            let opening = TabOpening(modifiers: flags)
            if selection != nil && opening != .background {
                toggle(flags.contains(.shift))
            } else {
                model.openFolderArticle(entry, preview: preview, opening: opening)
            }
        } label: {
            Group {
                if mode == .cards {
                    VStack(alignment: .leading, spacing: Style.gap) {
                        title
                        let summary = entry.excerpt(for: "")
                        Text(verbatim: summary.isEmpty ? Labels.missingSummary : summary)
                            .font(.system(size: Style.summary)).foregroundStyle(Ink.secondary)
                            .lineSpacing(Style.summarySpacing).lineLimit(Style.summaryLines)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: .zero)
                        HStack(spacing: Style.inline) {
                            tags
                            Spacer(minLength: .zero)
                            date
                        }
                    }.padding(.vertical, Style.inset)
                } else {
                    HStack(spacing: Style.gap) {
                        title
                        HStack(spacing: Style.inline) { tags }
                            .frame(maxWidth: Style.listTagWidth, alignment: .trailing)
                        date
                    }
                }
            }
            .modifier(FolderSurface(mode: mode, height: height, targeted: targeted || checked))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .help([entry.doc.title, hint, Labels.backgroundHint]
            .joined(separator: Labels.separator))
        .contextMenu {
            if !entry.mode.writable {
                Button(Labels.tab) {
                    model.openFolderTab(entry, preview: preview)
                }
            }
            if !opened {
                Button(Labels.background) {
                    model.openFolderArticle(entry, preview: preview, opening: .background)
                }
            }
            EntryActions(model: model, entry: entry, fromHome: true, preview: preview)
        }
    }

    private var title: some View {
        HStack(spacing: Style.inline) {
            if selection != nil {
                Image(systemName: checked ? FolderBatchUI.check : FolderBatchUI.blank)
                    .foregroundStyle(checked ? Ink.accent : Ink.secondary).font(.title3).accessibilityHidden(true)
            } else {
                Image(systemName: Style.articleIcon).foregroundStyle(Ink.accent).font(.title3)
            }
            Text(verbatim: entry.doc.title).font(.system(size: Style.name, weight: .semibold))
                .foregroundStyle(Ink.primary).lineLimit(Style.single)
            if model.pinnedDocuments.contains(entry.id) {
                Image(systemName: Style.pin).font(.caption).foregroundStyle(Ink.accent)
            }
            if model.local.favorites.contains(entry.id) {
                Image(systemName: Style.bookmark).font(.caption).foregroundStyle(Ink.accent)
            }
            Spacer(minLength: .zero)
            if model.editor(for: entry.id) != nil {
                Image(systemName: Style.openedIcon).font(.callout).foregroundStyle(Ink.accent)
                    .accessibilityLabel(Labels.alreadyOpen).help(Labels.alreadyOpen)
            } else if mode == .cards {
                Image(systemName: Style.openIcon).font(.callout).foregroundStyle(Ink.secondary)
            }
        }
    }

    private var date: some View {
        Text(entry.doc.modified.formatted(Desktop.dateFormat)).font(.caption.monospacedDigit())
            .fixedSize().foregroundStyle(Ink.secondary)
    }

    @ViewBuilder private var tags: some View {
        if entry.doc.tags.isEmpty {
            Text(entry.doc.sources.isEmpty ? Labels.noteTag : Labels.fileTag).font(.caption).foregroundStyle(Ink.secondary)
        } else {
            ForEach(entry.doc.tags.prefix(Style.maxLabels), id: \.self) { tag in
                Text(verbatim: Labels.hash + tag).font(.caption).foregroundStyle(Ink.accent).lineLimit(Style.single)
                    .layoutPriority(Style.tagPriority)
                    .padding(.vertical, Style.tagPadding).padding(.horizontal, Style.small)
                    .background(Ink.selected, in: RoundedRectangle(cornerRadius: Style.tagCorner))
            }
        }
    }
}
