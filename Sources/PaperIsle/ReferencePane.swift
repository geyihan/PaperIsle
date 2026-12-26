import SwiftUI
import IsleCore

private struct CompactMainPaneKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ExpandedBrowserCommandsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var expandedBrowserCommands: Bool {
        get { self[ExpandedBrowserCommandsKey.self] }
        set { self[ExpandedBrowserCommandsKey.self] = newValue }
    }

    var compactMainPane: Bool {
        get { self[CompactMainPaneKey.self] }
        set { self[CompactMainPaneKey.self] = newValue }
    }
}

struct PaneActionLabel: LabelStyle {
    let compact: Bool

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if compact { Label(configuration).labelStyle(.iconOnly) }
        else { Label(configuration).labelStyle(.titleAndIcon) }
    }
}

/// One stable editor subtree. Opening and resizing a reference must not rebuild
/// the NSTextView holding the left editor's selection or undo stack.
struct ReferenceSplit<Content: View>: View {
    private typealias Style = ReferencePolicy
    @ObservedObject var model: Workspace
    @ViewBuilder let content: () -> Content
    @AppStorage(WritingPanelStyle.referenceKey) private var savedWidth = Double.zero
    private var preferred: CGFloat? {
        get { savedWidth.isFinite && savedWidth > .zero ? savedWidth : nil }
        nonmutating set { savedWidth = newValue ?? .zero }
    }
    @UIState private var start: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let panels = model.activeEditor?.panels.state
            let entry = panels?.focused == true ? nil : model.referenceEntry
            let width = Style.width(total: proxy.size.width, preferred: preferred, split: panels?.split == true)
            let extra = entry == nil ? .zero : width + Style.divider
            let mainWidth = max(.zero, proxy.size.width - extra)
            HStack(spacing: .zero) {
                content()
                    .environment(\.compactMainPane, mainWidth < Style.compactBelow)
                    .environment(\.expandedBrowserCommands, mainWidth >= Desktop.launchSize.width)
                    .frame(width: mainWidth, height: proxy.size.height)
                    .clipped()
                if let entry {
                    handle(width: width, total: proxy.size.width)
                    ReferencePane(model: model, entry: entry)
                        .id(ReadingRevision(entry))
                        .frame(width: width, height: proxy.size.height)
                        .clipped()
                }
            }
        }
    }

    private func handle(width: CGFloat, total: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Ink.edge).frame(width: Style.precision)
            Capsule().fill(Ink.secondary).frame(width: Style.grip, height: Style.length)
        }
        .frame(width: Style.divider)
        .contentShape(Rectangle()).help(Style.drag)
        .onHover { inside in
            if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
        }
        .onTapGesture(count: Style.resetClicks) { preferred = nil }
        .gesture(DragGesture(minimumDistance: Style.precision, coordinateSpace: .global)
            .onChanged { value in
                let original = start ?? width
                start = original
                preferred = Style.width(total: total, preferred: original - value.translation.width)
            }
            .onEnded { _ in start = nil })
        .onDisappear { start = nil }
        .accessibilityElement().accessibilityLabel(Style.drag)
        .accessibilityAdjustableAction { direction in
            preferred = Style.width(total: total, preferred: width + (direction == .increment ? Style.step : -Style.step))
        }
    }
}

private struct ReferencePane: View {
    private typealias Style = ReferencePolicy
    @ObservedObject var model: Workspace
    let entry: Entry
    @StateObject private var reader: ReadingSession
    @Environment(\.colorScheme) private var scheme

    init(model: Workspace, entry: Entry) {
        self.model = model
        self.entry = entry
        // Suppress editing actions in the rendered page, even for a writable
        // document. Reference offsets must not replace the main reader's mark.
        _reader = StateObject(wrappedValue: ReadingSession(
            entry: Entry(library: entry.library, mode: .readOnly, doc: entry.doc), history: model.referenceHistory,
            pasted: model.editor(for: entry.id)?.input.pasted ?? []))
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.gap) {
                VStack(alignment: .leading, spacing: FolderPageLayout.rule) {
                    Text(Style.title).font(.caption.weight(.semibold)).foregroundStyle(Ink.accent)
                    Text(verbatim: model.searchPath(for: entry)).lineLimit(FolderPageLayout.single)
                        .truncationMode(.middle).font(.caption).foregroundStyle(Ink.secondary)
                        .help(model.searchPath(for: entry))
                }
                Spacer(minLength: .zero)
                if reader.source != nil {
                    IconButton(Style.mainSymbol, Style.main) { reader.open(nil) }
                }
                IconButton(Style.findSymbol, Style.find, active: reader.finding) { reader.perform(.find) }
                IconButton(model.activeEditorID == nil ? Style.promoteSymbol : Style.swapSymbol,
                           model.activeEditorID == nil ? Style.promote : Style.swap) { model.swapReference() }
                    .disabled(!model.canSwitchEditor)
                IconButton(Style.exitSymbol, Style.close) { model.closeReference() }
            }
            .padding(.horizontal, MistLayout.toolbarInset).padding(.vertical, MistLayout.gap)
            Divider()
            if reader.finding {
                FindBar(session: reader, reference: model.referenceFocus)
                Divider()
            }
            ReadingText(session: reader, format: .init(size: model.local.size, serif: model.serif,
                        focus: false, dark: scheme == .dark, style: model.appearance.style,
                        theme: model.appearance.documentTheme), action: follow, capture: nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Ink.sheet)
        .onAppear { model.referenceFocus.reader = reader }
        .onDisappear {
            if model.referenceFocus.reader === reader { model.referenceFocus.reader = nil }
            if model.referenceFocus.field === reader { model.referenceFocus.field = nil }
        }
    }

    private func follow(_ link: ReadingLink) {
        guard model.referenceFocus.reader === reader, model.referenceEntry?.id == entry.id else { return }
        switch link {
        case let .document(key):
            guard let shelf = model.shelves.first(where: { $0.id == key.library }),
                  let doc = shelf.library.documents.first(where: { $0.id == key.document }) else {
                model.notify(Style.unavailable)
                return
            }
            model.openReference(Entry(library: shelf.library, mode: shelf.mode, doc: doc))
        case let .original(id): reader.open(id)
        case let .preview(id), let .excerpt(id, _):
            guard let source = entry.doc.sources.first(where: { $0.id == id }) else { return }
            if case let .excerpt(_, locator) = link { model.panel = .source(entry, source, locator) }
            else { model.panel = .source(entry, source, "") }
        case .edit, .summary: break
        }
    }
}
