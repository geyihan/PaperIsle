import SwiftUI
import IsleCore

private enum TabLayout {
    static let height: CGFloat = 48, bodyHeight: CGFloat = 32, tabWidth: CGFloat = 174
    static let gap: CGFloat = 6, icon: CGFloat = 12, inset: CGFloat = 10, radius: CGFloat = 8
    static let dot: CGFloat = 7, close: CGFloat = 21, rule: CGFloat = 1
    static let library = "知识库", add = "新建笔记 ⌘N", list = "所有打开的标签"
    static let closeHelp = "关闭标签 ⌘W", edited = "尚未正式保存", error = "保存有误"
    static let search = "快速打开笔记 ⇧⌘P"
    static let left = "向左移动", right = "向右移动"
    static let leftIcon = "arrow.left", rightIcon = "arrow.right"
    static let orderHelp = "拖到另一个标签的位置，或右键调整顺序"
    static let libraryIcon = "books.vertical", fileIcon = "doc.text", dirtyIcon = "circle.fill"
    static let closeIcon = "xmark", addIcon = "plus", listIcon = "chevron.down"
    static let failure = "exclamationmark.circle"
}

struct EditorTabBar: View {
    static let height = TabLayout.height
    @ObservedObject var model: Workspace
    @UIState private var reveal: UUID?
    @UIState private var showingTabs = false
    private typealias Style = TabLayout

    var body: some View {
        HStack(spacing: Style.gap) {
            if model.activeEditorID != nil {
                IconButton(WritingSidebarStyle.symbol, WritingSidebarStyle.toggle, active: model.editors.showsWritingSidebar) {
                    if model.canSwitchEditor { model.editors.showsWritingSidebar.toggle() }
                }
            }
            Button { model.activateEditor(nil) } label: {
                Label(Style.library, systemImage: Style.libraryIcon)
                    .font(.body.weight(.medium)).fixedSize().padding(.horizontal, Style.inset)
                    .frame(height: Style.bodyHeight).contentShape(Rectangle())
                    .background(model.activeEditorID == nil ? Ink.selected : .clear,
                                in: RoundedRectangle(cornerRadius: Style.radius))
            }.buttonStyle(.plain).foregroundStyle(model.activeEditorID == nil ? Ink.accent : Ink.primary)
            Divider().frame(height: Style.close)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Style.gap) {
                        ForEach(model.editorTabs) { tab in
                            EditorTab(session: tab, selected: tab.id == model.activeEditorID, model: model) {
                                reveal = $0
                            }.id(tab.id)
                        }
                    }.padding(.horizontal, Style.rule)
                }
                .onChange(of: model.activeEditorID, initial: true) { _, current in
                    if let current { proxy.scrollTo(current) }
                }
                .onChange(of: model.editorTabs.count) { before, after in
                    guard after > before, model.activeEditorID == nil, let tab = model.editorTabs.last,
                          model.tabState.pendingVisits.contains(tab.id) else { return }
                    proxy.scrollTo(tab.id)
                }
                .onChange(of: reveal) { _, current in
                    guard let current else { return }
                    proxy.scrollTo(current)
                    reveal = nil
                }
            }
            SaveAllButton(model: model)
            IconButton(Workbench.quickSymbol, Style.search) { model.panel = .quickOpen }
            IconButton(Style.addIcon, Style.add) { model.newDocument() }
            IconButton(Style.listIcon, Style.list, active: showingTabs) { showingTabs.toggle() }
                .popover(isPresented: $showingTabs, arrowEdge: .bottom) { OpenTabPicker(model: model) }
        }
        .padding(.leading, MistLayout.lightsClearance).padding(.trailing, MistLayout.toolbarInset)
        .frame(height: Style.height)
        .background(Ink.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.edge).frame(height: Style.rule) }
        .disabled(model.inProgress || model.leavingEditors || model.editors.batchTarget != nil)
    }
}

private struct EditorTab: View {
    @ObservedObject var session: EditorSession
    let selected: Bool
    @ObservedObject var model: Workspace
    let reveal: (UUID) -> Void
    @UIState private var hovering = false
    @UIState private var targeted = false
    private typealias Style = TabLayout
    private var pinned: Bool { model.tabState.pinned.contains(session.id) }
    private var failed: Bool { !session.draftIssue.isEmpty || !session.error.isEmpty }
    private var icon: String {
        if session.isReadOnly { return ReadOnlyTabPolicy.symbol }
        return failed ? Style.failure : (session.needsDecision ? Style.dirtyIcon : Style.fileIcon)
    }
    private var subtitle: String {
        let shelf = model.shelves.first { $0.id == session.key.library && $0.mode.writable != session.isReadOnly }
        let name = shelf?.displayName ?? ""
        let path = shelf?.library.folderPath(session.input.folderID) ?? ""
        let status = session.isReadOnly ? (shelf?.mode.label ?? ReadOnlyTabPolicy.unavailable) :
            (failed ? Style.error : (session.needsDecision ? Style.edited : session.draftStatus))
        let help = model.editorTabs.count > EditorTabTransfer.single ? Style.orderHelp : ""
        return [name, path, session.tabName, status, pinned ? TabManagementPolicy.pinned : "", help].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var transfer: EditorTabTransfer {
        EditorTabTransfer(source: model.canArrangeEditors ? session.id : nil, version: model.tabState.orderVersion)
    }

    private func moveButton(_ title: String, _ symbol: String, by step: Int) -> some View {
        Button {
            guard let target = model.tabState.adjacent(to: session.id, by: step),
                  model.moveEditor(session.id, onto: target) else { return }
            reveal(session.id)
        } label: { Label(title, systemImage: symbol) }
        .disabled(!model.canArrangeEditors || model.tabState.adjacent(to: session.id, by: step) == nil)
    }

    @ViewBuilder private var tabActions: some View {
        Button(pinned ? TabManagementPolicy.unpin : TabManagementPolicy.pin) {
            if model.toggleEditorPin(session) { reveal(session.id) }
        }.disabled(model.panel != nil || !model.canSwitchEditor)
        Button(ReferencePolicy.open) { model.openReference(tab: session) }
            .disabled(!model.canReference(tab: session))
        Button(TabManagementPolicy.closeOthers) { model.closeOtherEditors(keeping: session) }
            .disabled(!model.canCloseOtherEditors(keeping: session))
            .help(TabManagementPolicy.closeHelp)

        moveButton(Style.left, Style.leftIcon, by: TabPolicy.previous)
        moveButton(Style.right, Style.rightIcon, by: TabPolicy.next)
    }

    var body: some View {
        let highlight = targeted && model.canArrangeEditors
        HStack(spacing: Style.gap) {
            Button { model.activateEditor(session.id) } label: {
                HStack(spacing: Style.gap) {
                    if pinned {
                        Image(systemName: TabManagementPolicy.pinIcon).font(.caption)
                            .foregroundStyle(Ink.accent).accessibilityLabel(TabManagementPolicy.pinned)
                    }
                    Image(systemName: icon)
                        .font(.system(size: session.needsDecision && !failed ? Style.dot : Style.icon))
                        .frame(width: Style.icon)
                        .foregroundStyle(failed ? Color.red : (selected || session.needsDecision ? Ink.accent : Ink.secondary))
                    Text(session.tabName).lineLimit(1).truncationMode(.middle)
                        .font(.body.weight(selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: Style.bodyHeight).contentShape(Rectangle())
            }.buttonStyle(.plain).help(subtitle)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityActions { tabActions }
                .draggable(transfer) {
                    Label(session.tabName, systemImage: icon)
                        .lineLimit(1).truncationMode(.middle).padding(.horizontal, Style.inset)
                        .frame(width: Style.tabWidth, height: Style.bodyHeight)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Style.radius))
                }
            Button { model.closeEditor(session) } label: {
                Image(systemName: Style.closeIcon).font(.caption)
                    .frame(width: Style.close, height: Style.close).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Ink.secondary)
                .help(Style.closeHelp).accessibilityLabel("关闭「\(session.tabName)」")
        }
        .padding(.leading, Style.inset).padding(.trailing, Style.gap)
        .frame(width: Style.tabWidth, height: Style.bodyHeight)
        .background(highlight ? Ink.selected : (selected ? Ink.sheet : (hovering ? Ink.wash : .clear)),
                    in: RoundedRectangle(cornerRadius: Style.radius))
        .overlay {
            RoundedRectangle(cornerRadius: Style.radius)
                .strokeBorder(highlight ? Ink.accent : (selected ? Ink.edge : .clear), lineWidth: Style.rule)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .contextMenu { tabActions }
        .dropDestination(for: EditorTabTransfer.self) { items, _ in
            guard let source = model.tabState.dragSource(items),
                  model.moveEditor(source, onto: session.id) else { return false }
            reveal(source)
            return true
        } isTargeted: { over in
            targeted = over
            if over && model.canArrangeEditors { reveal(session.id) }
        }
    }
}

/// Restore the tab strip immediately. Allocate the text view on first visit,
/// then retain that exact view for selection, scroll position and undo.
private struct MountedEditor: View {
    @UIState private var visited = false
    @ObservedObject var session: EditorSession
    let active: Bool

    var body: some View {
        if active || visited {
            EditorPane(session: session, active: active).onAppear { visited = true }
        }
    }
}

struct EditorStack: View {
    @ObservedObject var model: Workspace

    var body: some View {
        GeometryReader { proxy in
            let width = WritingSidebarStyle.width
            let visible = model.editors.showsWritingSidebar && model.activeEditorID != nil
            let reserved = visible && proxy.size.width >= width + ReferencePolicy.leftMinimum ? width : .zero
            ZStack(alignment: .leading) {
                editors
                    .environment(\.compactMainPane, proxy.size.width - reserved < ReferencePolicy.compactBelow)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, reserved)
                if visible, let active = model.activeEditor {
                    WritingSidebar(model: model, active: active).frame(width: width)
                }
            }.disabled(model.editors.batchTarget != nil)
        }
    }

    private var editors: some View {
        ZStack {
            ForEach(model.editorTabs) { session in
                let active = model.activeEditorID == session.id
                if let reading = session.reading {
                    if active, let entry = reading.resolve(in: model.shelves) {
                        ReadOnlyTabPane(model: model, entry: entry, tabID: session.id)
                    }
                } else {
                    MountedEditor(session: session, active: active)
                        .opacity(active ? 1 : 0).allowsHitTesting(active).accessibilityHidden(!active)
                }
            }
        }
        .environmentObject(model)
        .confirmationDialog("关闭「\(model.closingEditor?.tabName ?? TabPolicy.untitled)」？",
            isPresented: Binding(get: { model.closingEditor != nil }, set: { if !$0 { model.closingEditor = nil } }),
            titleVisibility: .visible, presenting: model.closingEditor) { session in
            if session.ready {
                Button(TabPolicy.saveClose) { Task { await session.finish(.save, dismiss: true) } }
            }
            if session.canKeep {
                Button(TabPolicy.draftClose) { Task { await session.finish(.keep) } }
            }
            if session.canSaveAsNewDraft {
                Button(WritingPolicy.copyAction) {
                    model.closingEditor = nil
                    Task { await session.saveAsNewDraft() }
                }
            }
            Button(TabPolicy.discard, role: .destructive) { Task { await session.finish(.discard) } }
            Button(TabPolicy.resume, role: .cancel) {}
        } message: { session in
            if session.canSaveAsNewDraft { Text(WritingPolicy.copyNotice) }
            else { Text("仅关闭这篇笔记。\(WritingPolicy.newAttachment)") }
        }
    }
}
