import SwiftUI
import IsleCore

enum TabLayout {
    static let height: CGFloat = 48, bodyHeight: CGFloat = 36, tabWidth: CGFloat = 184
    static let minimumWidth: CGFloat = 144
    static let gap: CGFloat = 6, icon: CGFloat = 12, inset: CGFloat = 10, radius: CGFloat = 8
    static let dot: CGFloat = 7, divider: CGFloat = 21, close: CGFloat = 32
    static let closeBadge: CGFloat = 22, closeRadius: CGFloat = 6
    static let rule: CGFloat = 1, highlightRule: CGFloat = 2
    static let library = "知识库", add = "新建笔记 ⌘N", list = "所有打开的标签 ⇧⌘\\"
    static let closeHelp = "关闭标签 ⌘W，也可中键点击标签", edited = "尚未正式保存", error = "保存有误"
    static let search = Workbench.quickHelp
    static let left = "向左移动", right = "向右移动"
    static let leftIcon = "arrow.left", rightIcon = "arrow.right"
    static let orderHelp = "拖到另一个标签的位置，或右键调整顺序"
    static let separator = " · "
    static let libraryIcon = "books.vertical", fileIcon = "doc.text", dirtyIcon = "circle.fill"
    static let closeIcon = "xmark", addIcon = "plus", listIcon = "chevron.down"
    static let failure = "exclamationmark.circle"

    static func overflows(available: CGFloat, count: Int) -> Bool {
        guard count > .zero, available.isFinite else { return false }
        return CGFloat(count) * (minimumWidth + gap) - gap + rule * 2 > available
    }

    // Keep a readable title and a separate close target, even with many open files.
    static func width(available: CGFloat, count: Int) -> CGFloat {
        guard count > .zero, available.isFinite, available > .zero else { return tabWidth }
        // Divide by the number that can actually be seen, not all the offscreen tabs.
        let space = available - rule * 2 + gap
        let capacity = max(1, (space / (minimumWidth + gap)).rounded(.down))
        let width = space / min(CGFloat(count), capacity) - gap
        return min(tabWidth, max(minimumWidth, width))
    }
}

struct EditorTabBar: View {
    static let height = TabLayout.height
    @ObservedObject var model: Workspace
    @UIState private var reveal: UUID?
    @UIState private var showingTabs = false
    private typealias Style = TabLayout

    var body: some View {
        HStack(spacing: Style.gap) {
            if let active = model.activeEditor, model.libraryEditor == nil {
                IconButton(WritingSidebarStyle.symbol, WritingPanelStyle.showSidebar,
                    active: model.editors.directoryFits && model.editors.showsWritingSidebar || model.editors.directoryPopover) {
                    model.toggleWritingDirectory()
                }
                .disabled(active.panels.state.focused)
                .popover(isPresented: Binding(get: { model.editors.directoryPopover },
                    set: { model.editors.directoryPopover = $0 }), arrowEdge: .bottom) {
                    WritingSidebar(model: model, active: active)
                        .frame(width: WritingPaneLayout.inspectorWidth, height: WritingPanelStyle.height)
                }
                .onChange(of: active.id) { model.editors.directoryPopover = false }
            } else {
                // Keep the library and document targets in place when returning to the library.
                Color.clear.frame(width: ControlLayout.width, height: ControlLayout.height)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            Button { model.returnToLibrary() } label: {
                Label(Style.library, systemImage: Style.libraryIcon)
                    .font(.body.weight(.medium)).fixedSize().padding(.horizontal, Style.inset)
                    .frame(height: Style.bodyHeight).contentShape(Rectangle())
                    .background(model.visibleTabSelection == nil ? Ink.selected : .clear,
                                in: RoundedRectangle(cornerRadius: Style.radius))
            }.buttonStyle(.plain).foregroundStyle(model.visibleTabSelection == nil ? Ink.accent : Ink.primary)
                .accessibilityAddTraits(model.visibleTabSelection == nil ? .isSelected : [])
            Divider().frame(height: Style.divider)
            documents
            SaveAllButton(model: model)
            IconButton(Workbench.quickSymbol, Style.search) { model.panel = .quickOpen }
            IconButton(Style.addIcon, Style.add) { model.newDocument() }
            IconButton(Style.listIcon, Style.list, active: showingTabs) {
                if model.canSwitchEditor { showingTabs.toggle() }
            }
                .keyboardShortcut(TabPolicy.showTabsKey, modifiers: [.command, .shift])
                .popover(isPresented: $showingTabs, arrowEdge: .bottom) { OpenTabPicker(model: model) }
        }
        .padding(.leading, MistLayout.lightsClearance).padding(.trailing, MistLayout.toolbarInset)
        .frame(height: Style.height)
        .background(Ink.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.edge).frame(height: Style.rule) }
        .disabled(model.inProgress || model.leavingEditors || model.editors.batchTarget != nil)
    }

    private var documents: some View {
        GeometryReader { viewport in
            let overflow = Style.overflows(available: viewport.size.width, count: model.visibleEditorTabs.count)
            let available = viewport.size.width - (overflow ? ControlLayout.width * 2 : .zero)
            let width = Style.width(available: available, count: model.visibleEditorTabs.count)
            HStack(spacing: .zero) {
                if overflow {
                    IconButton("chevron.left", "上一个标签 ⇧⌘[") { model.cycleEditor(TabPolicy.previous) }
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Style.gap) {
                            ForEach(model.visibleEditorTabs) { tab in
                                EditorTab(session: tab, selected: tab.id == model.visibleTabSelection, width: width, model: model) {
                                    reveal = $0
                                }.id(tab.id)
                            }
                        }.padding(.horizontal, Style.rule)
                    }
                    .onChange(of: model.visibleTabSelection, initial: true) { _, current in
                        if let current { proxy.scrollTo(current) }
                    }
                    .onChange(of: available) { _, _ in
                        if let current = model.visibleTabSelection { proxy.scrollTo(current) }
                    }
                    .onChange(of: model.visibleEditorTabs.count) { before, after in
                        guard after > before, model.visibleTabSelection == nil, let tab = model.visibleEditorTabs.last,
                              model.tabState.pendingVisits.contains(tab.id) else { return }
                        proxy.scrollTo(tab.id)
                    }
                    .onChange(of: reveal) { _, current in
                        guard let current else { return }
                        proxy.scrollTo(current)
                        reveal = nil
                    }
                }
                if overflow {
                    IconButton("chevron.right", "下一个标签 ⇧⌘]") { model.cycleEditor(TabPolicy.next) }
                }
            }
        }.frame(height: Style.bodyHeight)
    }
}

private struct EditorTab: View {
    @ObservedObject var session: EditorSession
    let selected: Bool
    let width: CGFloat
    @ObservedObject var model: Workspace
    let reveal: (UUID) -> Void
    @UIState private var hovering = false
    @UIState private var closeHovering = false
    @UIState private var targeted = false
    private typealias Style = TabLayout
    private var pinned: Bool { model.tabState.pinned.contains(session.id) }
    private var failed: Bool { !session.draftIssue.isEmpty || !session.error.isEmpty }
    private var icon: String {
        if session.isReadOnly { return ReadOnlyTabPolicy.symbol }
        return failed ? Style.failure : (session.needsDecision ? Style.dirtyIcon : Style.fileIcon)
    }
    private var details: (help: String, value: String) {
        let shelf = model.shelves.first { $0.id == session.key.library && $0.mode.writable != session.isReadOnly }
        let name = shelf?.displayName ?? ""
        let path = shelf?.library.folderPath(session.input.folderID) ?? ""
        let status = session.isReadOnly ? (shelf?.mode.label ?? ReadOnlyTabPolicy.unavailable) :
            (failed ? Style.error : (session.needsDecision ? Style.edited : session.draftStatus))
        let help = model.editorTabs.count > EditorTabTransfer.single ? Style.orderHelp : ""
        let pin = pinned ? TabManagementPolicy.pinned : ""
        let full = [name, path, session.tabName, status, pin, help]
        let value = [name, path, status, pin]
        return (full.filter { !$0.isEmpty }.joined(separator: Style.separator),
                value.filter { !$0.isEmpty }.joined(separator: Style.separator))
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
        let description = details
        HStack(spacing: .zero) {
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
                .padding(.leading, Style.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Style.bodyHeight).contentShape(Rectangle())
            }.buttonStyle(NavigationPressStyle()).help(description.help)
                .accessibilityLabel(Text(verbatim: session.tabName))
                .accessibilityValue(Text(verbatim: description.value))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityActions { tabActions }
                .draggable(transfer) {
                    Label(session.tabName, systemImage: icon)
                        .lineLimit(1).truncationMode(.middle).padding(.horizontal, Style.inset)
                        .frame(width: width, height: Style.bodyHeight)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Style.radius))
                }
            Button { model.closeEditor(session) } label: {
                Image(systemName: Style.closeIcon).font(.caption)
                    .frame(width: Style.closeBadge, height: Style.closeBadge)
                    .background(closeHovering ? Ink.edge : .clear,
                                in: RoundedRectangle(cornerRadius: Style.closeRadius))
                    .frame(width: Style.close, height: Style.bodyHeight).contentShape(Rectangle())
            }.buttonStyle(NavigationPressStyle()).foregroundStyle(closeHovering ? Ink.primary : Ink.secondary)
                .onHover { closeHovering = $0 }
                .help(Style.closeHelp).accessibilityLabel("关闭「\(session.tabName)」")
        }
        .frame(width: width, height: Style.bodyHeight)
        .background(highlight || selected ? Ink.selected : (hovering ? Ink.wash : .clear),
                    in: RoundedRectangle(cornerRadius: Style.radius))
        .overlay {
            RoundedRectangle(cornerRadius: Style.radius)
                .strokeBorder(highlight ? Ink.accent : (selected ? Ink.edge : .clear),
                              lineWidth: highlight ? Style.highlightRule : Style.rule)
                .allowsHitTesting(false)
        }
        .background(EditorTabHit(id: session.id, registry: model.editors.tabHits))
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

    @AppStorage(WritingPanelStyle.directoryKey) private var preferred = Double(WritingPaneLayout.defaultWidth)

    var body: some View {
        GeometryReader { proxy in
            let state = model.activeEditor?.panels.state ?? WritingPanels.State()
            let visible = model.editors.showsWritingSidebar && model.visibleTabSelection != nil
            let plan = WritingPaneLayout(width: proxy.size.width, preferred: preferred,
                directory: visible, inspector: state.inspector, split: state.split, focused: state.focused)
            let fits = !state.focused && plan.editor + plan.sidebar >= WritingPaneLayout.minimumWidth +
                (state.split ? WritingPaneLayout.minimumSplit : WritingPaneLayout.minimumEditor)
            ZStack(alignment: .leading) {
                editors
                    .environment(\.writingPanePlan, plan)
                    .environment(\.compactMainPane, plan.editor < WritingPanelStyle.compactBelow)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, plan.sidebar)
                if plan.sidebar > .zero, let active = model.activeEditor {
                    HStack(spacing: .zero) {
                        WritingSidebar(model: model, active: active)
                        WritingDirectoryDivider(width: plan.sidebar, preferred: $preferred)
                    }.frame(width: plan.sidebar).clipped()
                }
            }
            .onChange(of: fits, initial: true) { _, value in
                model.editors.directoryFits = value
                if value { model.editors.directoryPopover = false }
            }
            .onChange(of: state.focused) { model.editors.directoryPopover = false }
            .disabled(model.editors.batchTarget != nil)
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
            Button(TabPolicy.resume, role: .cancel) { model.editors.libraryEditing?.returnToFolder = false }
        } message: { session in
            if session.canSaveAsNewDraft { Text(WritingPolicy.copyNotice) }
            else { Text("仅关闭这篇笔记。\(WritingPolicy.newAttachment)") }
        }
    }
}
