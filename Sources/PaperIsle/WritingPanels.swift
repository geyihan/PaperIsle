import SwiftUI
import Observation

/// Only explicit divider changes are written to this Mac. The widths left by
/// a small window or a second article must never overwrite the user's choices.
enum WritingPanelStyle {
    static let directoryKey = "PaperIsle.writing.directoryWidth"
    static let referenceKey = "PaperIsle.writing.referenceWidth"
    static let height: CGFloat = 402
    static let compactBelow: CGFloat = 960
    static let inspectorIcon = "sidebar.right"
    static let inspectorHint = "文档信息 ⌥⌘]"
    static let resize = "调整写作目录宽度，双击恢复默认"
    static let showSidebar = "写作目录 ⌥⌘["
    static let sidebarKey: KeyEquivalent = "["
    static let inspectorKey: KeyEquivalent = "]"
}

/// Layout flags belong to one tab. Switching to a reader must not open
/// another document's inspector or discard its outline preference.
@Observable final class WritingPanels {
    var state = State()
    struct State: Equatable {
        var focused = false
        var split = false
        var inspector = false
    }
}

private struct PanePlanKey: EnvironmentKey {
    static let defaultValue = WritingPaneLayout(width: Desktop.launchSize.width,
        preferred: WritingPaneLayout.defaultWidth, directory: false, inspector: false, split: false, focused: false)
}

extension EnvironmentValues {
    var writingPanePlan: WritingPaneLayout {
        get { self[PanePlanKey.self] }
        set { self[PanePlanKey.self] = newValue }
    }
}

extension Workspace {
    func toggleWritingDirectory() {
        guard canSwitchEditor, let editor = activeEditor, !editor.panels.state.focused else { return }
        if editors.directoryFits { editors.showsWritingSidebar.toggle() }
        else { editors.directoryPopover.toggle() }
    }
}

struct WritingDirectoryDivider: View {
    let width: CGFloat
    @Binding var preferred: Double
    @UIState private var start: CGFloat?
    private typealias Style = ReferencePolicy

    var body: some View {
        ZStack {
            Rectangle().fill(Ink.edge).frame(width: Style.precision)
            Capsule().fill(Ink.secondary).frame(width: Style.grip, height: Style.length)
        }
        .frame(width: Style.divider)
        .contentShape(Rectangle()).help(WritingPanelStyle.resize)
        .onHover { inside in
            if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
        }
        .onTapGesture(count: Style.resetClicks) { preferred = WritingPaneLayout.defaultWidth }
        .gesture(DragGesture(minimumDistance: Style.precision, coordinateSpace: .global)
            .onChanged { value in
                let original = start ?? width
                start = original
                preferred = WritingPaneLayout.clamped(original + value.translation.width)
            }
            .onEnded { _ in start = nil })
        .accessibilityElement().accessibilityLabel(WritingPanelStyle.resize)
        .accessibilityValue("\(Int(width)) 点")
        .accessibilityAdjustableAction { direction in
            preferred = WritingPaneLayout.clamped(width + (direction == .increment ? Style.step : -Style.step))
        }
    }
}

/// Backlinks are based on the saved IDs in this exact mount. Never match a
/// title or search other libraries while rendering a draft.
struct WritingBacklinks: View {
    let shelf: Shelf
    let documentID: UUID
    let open: (Entry) -> Void
    @UIState private var result: (key: Request, rows: [DocumentRelationIndex.Row])?

    private struct Request: Equatable {
        let root: URL
        let revision: UUID
        let id: EntryKey
    }

    var body: some View {
        let library = shelf.library
        let request = Request(root: library.root, revision: library.revision,
                              id: EntryKey(library: library.id, document: documentID))
        VStack(alignment: .leading, spacing: WritingLayout.compact) {
            Divider()
            Text("反向链接").font(.headline)
            if let result, result.key == request {
                if result.rows.isEmpty {
                    Text("本库还没有其他文章链接到这里").font(.caption).foregroundStyle(Ink.secondary)
                }
                LazyVStack(alignment: .leading) {
                    ForEach(result.rows) { row in
                        Button {
                            guard let id = row.key, id.library == library.id,
                                  let doc = library.documents.first(where: { $0.id == id.document }) else { return }
                            open(Entry(library: library, mode: shelf.mode, doc: doc))
                        } label: {
                            Label(row.title, systemImage: ReferencePolicy.openSymbol).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading).navigationTarget()
                        }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                            .help(row.detail + " · " + ReferencePolicy.open)
                    }
                }
            }
        }.task(id: request) {
            guard let doc = library.documents.first(where: { $0.id == documentID }) else { return }
            let entry = Entry(library: library, mode: shelf.mode, doc: doc)
            let job = Task.detached(priority: .utility) { DocumentRelationIndex(entry).incoming }
            let rows = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            if !Task.isCancelled { result = (request, rows) }
        }
    }
}
