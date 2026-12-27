import SwiftUI
import AppKit
import OSLog
import IsleCore

enum MarkdownLayout {
    static let gap: CGFloat = 6
    static let inset: CGFloat = 5
    static let dividerHeight: CGFloat = 16
    static let lineGap: CGFloat = 6
    static let highlightOpacity: CGFloat = 0.55
    static let find: KeyEquivalent = "f"
    static let next: KeyEquivalent = "g"
    static let bold: KeyEquivalent = "b"
    static let italic: KeyEquivalent = "i"
    static let returnKeys: Set<String> = ["\r", "\n", "\u{3}"]
    static let historyKey = "z"
    static let historyModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
    static let undoName = "正文修改"
    static let formatName = "Markdown 格式"
    static let replaceName = "替换正文"
    static let continuationName = "列表与引用换行"
    static let removeMarkerName = "移除列表或引用标记"
    static let lineBreakName = "插入换行"
    static let startCodeName = "插入代码块"
    static let exitCodeName = "退出代码块"
    static let toggleName = "切换任务完成状态"
    static let writingName = "替换所选文字"
    static let log = Logger(subsystem: Policy.subsystem, category: "editor")
}

struct MarkdownControls<Details: View>: View {
    @ObservedObject var session: MarkdownSession
    let active: Bool
    @ViewBuilder let details: () -> Details
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @Environment(\.compactMainPane) private var compact
    @FocusState private var findFocus: Field?
    @UIState private var confirm = false

    private enum Field { case query, replacement }
    private typealias Layout = MarkdownLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                if active && !session.focused { controls } else { Spacer() }
                details().labelStyle(PaneActionLabel(compact: compact))
            }
            if active {
                if session.finding { searchBar }
                if let issue = session.issue {
                    Text(issue).font(.callout).foregroundStyle(Ink.accent)
                        .lineLimit(2).help(issue)
                }
            }
        }
        .onChange(of: active) { _, visible in
            if !visible { findFocus = nil; confirm = false }
        }
        .onChange(of: session.finding) { _, finding in
            if active && finding { findFocus = .query }
        }
        .onChange(of: appleWritingEnabled) { _, enabled in
            if !enabled { session.cancelWriting() }
        }
        .sheet(item: $session.table, onDismiss: {
            guard let view = session.view, view.isEditable else { return }
            view.window?.makeFirstResponder(view)
        }) { request in
            MarkdownTableEditor(request: request) { draft in
                try session.applyTable(draft, to: request)
            }
        }
        .sheet(item: $session.writing) { selection in
            AppleWritingSheet(context: .markdown, text: selection.text,
                              isCurrent: { appleWritingEnabled && session.writing?.id == selection.id && session.isCurrent(selection) },
                              apply: { text in
                guard appleWritingEnabled, session.writing?.id == selection.id else { throw AppleWritingUI.stale }
                try session.applyWritingResult(text, to: selection)
            })
        }
        .confirmationDialog("替换当前正文中的全部 \(session.count) 处匹配？",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button(session.replacement.isEmpty ? "全部删除" : "全部替换", role: .destructive) {
                session.replace(all: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅修改当前文档的 Markdown 正文，包含链接和代码。保存前可用 ⌘Z 撤销。")
        }
    }

    private var controls: some View {
        HStack(spacing: .zero) {
            Menu {
                Button("一级标题") { session.format(.title) }
                Button("二级标题") { session.format(.section) }
                Button("三级标题") { session.format(.subsection) }
                Divider()
                Button("高亮文字") { session.format(.highlight) }
                Button("行内公式") { session.format(.formula) }
                if session.mode == .live {
                    Divider()
                    Button("复制当前代码块") { session.performCodeAction(.copy) }
                    Menu("设置代码语言") {
                        Button(MarkdownCodeAction.plain) { session.performCodeAction(.language("")) }
                        ForEach(MarkdownCodeAction.languages, id: \.self) { name in
                            Button(name) { session.performCodeAction(.language(name)) }
                        }
                    }
                }
                if compact {
                    Divider()
                    Button("删除线") { session.format(.strike) }
                    Button("行内代码") { session.format(.code) }
                    Button("引用") { session.format(.quote) }
                    Button("无序列表") { session.format(.list) }
                    Button("任务列表") { session.format(.task) }
                    Button(TableEditorPolicy.title) { session.openTable() }
                    Button(MarkdownWikiPolicy.hint) { session.startWiki() }
                        .disabled(session.finding || session.hasPendingInput)
                    Divider()
                    Button("撤销正文修改 ⌘Z") { session.view?.performHistory(redo: false) }
                    Button("重做正文修改 ⇧⌘Z") { session.view?.performHistory(redo: true) }
                }
            } label: { Text("格式").navigationTarget() }
                .menuStyle(.borderlessButton).fixedSize()
                .help("设置当前行或所选行的标题层级，再选同一项可取消")
            Divider().frame(height: Layout.dividerHeight).padding(.horizontal, Layout.gap)
            inline(.bold).keyboardShortcut(Layout.bold)
            inline(.italic).keyboardShortcut(Layout.italic)
            if !compact {
                inline(.strike)
                inline(.code)
                Divider().frame(height: Layout.dividerHeight).padding(.horizontal, Layout.gap)
                IconButton("text.quote", "引用") { session.format(.quote) }
                IconButton("list.bullet", "无序列表") { session.format(.list) }
                IconButton(Workbench.checklistSymbol, "将当前行或所选行设为任务，保留已有勾选状态") {
                    session.format(.task)
                }
                IconButton(TableEditorPolicy.symbol, TableEditorPolicy.title) { session.openTable() }
                IconButton(MarkdownWikiPolicy.symbol, MarkdownWikiPolicy.hint) { session.startWiki() }
                    .disabled(session.finding || session.hasPendingInput)
                Divider().frame(height: Layout.dividerHeight).padding(.horizontal, Layout.gap)
                IconButton("arrow.uturn.backward", "撤销正文修改 ⌘Z") { session.view?.performHistory(redo: false) }
                IconButton("arrow.uturn.forward", "重做正文修改 ⇧⌘Z") { session.view?.performHistory(redo: true) }
            }
            Spacer(minLength: .zero)
            if appleWritingEnabled {
                IconButton(AppleWritingUI.symbol, AppleWritingUI.title) {
                    guard appleWritingEnabled else { return }
                    session.writing = session.writingSelection()
                }
            }
            IconButton("magnifyingglass", "在正文中查找与替换 ⌘F", active: session.finding) {
                openSearch()
            }.keyboardShortcut(Layout.find)
        }
    }

    private func inline(_ command: WritingInlineCommand) -> some View {
        IconButton(command.symbol, command.label) { session.format(command.format) }
    }

    private func openSearch() {
        session.startSearch()
        findFocus = .query
    }

    private func closeSearch() {
        findFocus = nil
        session.endSearch()
    }

    private var searchBar: some View {
        VStack(spacing: Layout.gap) {
            HStack(spacing: Layout.gap) {
                TextField("查找当前正文", text: $session.query)
                    .focused($findFocus, equals: .query)
                    .onSubmit { session.step(forward: true) }
                    .onExitCommand { closeSearch() }
                Text(session.counter).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Aa") { session.matchCase.toggle() }
                    .foregroundStyle(session.matchCase ? Ink.accent : Ink.secondary)
                    .help("区分大小写").accessibilityLabel("区分大小写")
                    .accessibilityValue(session.matchCase ? "开" : "关")
                Button { session.step(forward: false) } label: { Image(systemName: "chevron.up") }
                    .disabled(session.count == 0).help("上一处 ⇧⌘G").accessibilityLabel("上一处")
                    .keyboardShortcut(Layout.next, modifiers: [.command, .shift])
                Button { session.step(forward: true) } label: { Image(systemName: "chevron.down") }
                    .disabled(session.count == 0).help("下一处 ⌘G").accessibilityLabel("下一处")
                    .keyboardShortcut(Layout.next)
                Button { closeSearch() } label: { Image(systemName: "xmark") }
                    .help("结束查找").accessibilityLabel("结束查找")
            }
            HStack(spacing: Layout.gap) {
                TextField("替换为（留空删除）", text: $session.replacement)
                    .focused($findFocus, equals: .replacement)
                    .onExitCommand { closeSearch() }
                Button("替换") { session.replace(all: false) }.disabled(session.count == 0)
                    .help("替换当前匹配并定位下一处")
                Button("全部替换…") { confirm = true }.disabled(session.count == 0)
            }
        }.controlSize(.small)
    }
}

@MainActor final class MarkdownTextView: NSTextView {
    let typography = MarkdownTypesetter()
    let inlineTable = MarkdownInlineTable()
    private var pictureDrag: PictureDrag?
    var pictures = PictureSet.empty
    let selectionTools = WritingSelectionTools()
    let wiki = MarkdownWikiOverlay()
    private let history = UndoManager()
    private lazy var canvas = DocumentCanvas(self)
    private lazy var originalCursor = insertionPointColor
    private(set) var theme: DocumentTheme = .standard
    override var undoManager: UndoManager? { history }
    override var acceptsFirstResponder: Bool { isEditable && super.acceptsFirstResponder }
    var didUnmark: (() -> Void)?
    var updatingMark = false

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable, ImagePaste.accepts(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if let session = delegate as? MarkdownSession, session.pasteImage(from: .general) { return }
        super.paste(sender)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        PictureEditing.dragTypes + super.acceptableDragTypes
    }

    override func dragOperation(for dragInfo: NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
        let standard = super.dragOperation(for: dragInfo, type: type)
        guard PictureEditing.accepts(dragInfo.draggingPasteboard) else { return standard }
        guard isEditable, !hasMarkedText(), !updatingMark, !inlineTable.active,
              dragInfo.draggingSourceOperationMask.contains(.copy) else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        guard PictureEditing.accepts(board) else { return super.performDragOperation(sender) }
        defer { cleanUpAfterDragOperation() }
        guard let session = delegate as? MarkdownSession, !session.hasPendingInput,
              sender.draggingSourceOperationMask.contains(.copy) else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let insertion = characterIndexForInsertion(at: point)
        return session.pasteImage(from: board, at: insertion)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelPictureDrag()
        selectionTools.dismiss()
        wiki.dismiss()
        return true
    }

    /// Keep the same editor, plain-text storage, typing metrics and undo stack.
    /// A pending change is retried when the input method commits its marked text.
    func applyTheme(_ next: DocumentTheme) -> Bool {
        guard theme != next, !updatingMark, !hasMarkedText() else { return false }
        let cursor = originalCursor
        let palette = next.palette
        canvas.apply(palette, to: self)
        textColor = palette?.body ?? .labelColor
        insertionPointColor = palette?.body ?? cursor
        theme = next
        return true
    }

    // The sheet's Edit menu can be disabled even when the text view owns
    // undoable edits. Route only the first responder's own history shortcuts.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(MarkdownLayout.historyModifiers)
        if window?.firstResponder === self, modifiers == .command, handleModifiedReturn(event) { return true }
        if window?.firstResponder === self, event.charactersIgnoringModifiers?.lowercased() == MarkdownLayout.historyKey,
           modifiers == .command || modifiers == [.command, .shift] {
            performHistory(redo: modifiers.contains(.shift))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func performHistory(redo: Bool) {
        guard isEditable, !hasMarkedText(), !updatingMark, inlineTable.finish() else { return }
        wiki.dismiss()
        window?.makeFirstResponder(self)
        breakUndoCoalescing()
        if redo {
            guard history.canRedo else { return }
            history.redo()
        } else {
            guard history.canUndo else { return }
            history.undo()
        }
        (delegate as? MarkdownSession)?.commit()
        scrollRangeToVisible(selectedRange())
    }

    // Undo runs the group in reverse. Register before deleting a marker
    // to restore its caret on undo, or after inserting a fence for redo.
    func rememberCaret(_ caret: NSRange, restoreOnUndo: Bool) {
        history.registerUndo(withTarget: self) { editor in
            if restoreOnUndo, (try? MarkdownPolicy.check(caret, in: editor.string)) != nil {
                editor.setSelectedRange(caret)
            }
            editor.rememberCaret(caret, restoreOnUndo: !restoreOnUndo)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        _ = typography.decorations(in: self, rect: rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        _ = MarkdownGrid.draw(typography.grids, in: self, dirty: dirtyRect, theme: theme)
        _ = MarkdownPicture.draw(typography.pictures, in: self, dirty: dirtyRect)
        pictureDrag?.draw(in: visibleRect)
    }

    override func layout() {
        super.layout()
        inlineTable.layout(in: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        pictureMenu(for: event) ?? inlineTable.menu(for: event, in: self)
            ?? codeMenu(for: event, headerOnly: false) ?? super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard inlineTable.finish() else { return }
        if event.clickCount == 1, let menu = codeMenu(for: event, headerOnly: true) {
            if menu.numberOfItems == 1, let copy = menu.items.first { codeAction(copy) }
            else { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        var frame = NSRect.zero
        if let session = delegate as? MarkdownSession, session.writingTarget === self, !session.hasPendingInput,
           let hit = MarkdownPicture.draw(typography.pictures, in: self, dirty: visibleRect, hit: point,
                                          hitFrame: { frame = $0 }) {
            window?.makeFirstResponder(self)
            wiki.dismiss()
            selectionTools.dismiss()
            pictureDrag = PictureDrag(revision: session.writingRevision, range: hit, frame: frame, start: point)
            return
        }
        selectionTools.dismiss()
        wiki.dismiss()
        if isEditable, typography.live, event.clickCount == 1,
           let hit = MarkdownGrid.draw(typography.grids, in: self, dirty: visibleRect, theme: theme,
                                       hit: convert(event.locationInWindow, from: nil)) {
            inlineTable.begin(hit, in: self)
            return
        }
        if isEditable, typography.live, event.clickCount == 1,
           let session = delegate as? MarkdownSession,
           let prefix = typography.decorations(in: self, rect: visibleRect,
                                               hit: convert(event.locationInWindow, from: nil)) {
            session.toggleTask(at: prefix)
            return
        }
        super.mouseDown(with: event)
    }

    private func cancelPictureDrag() {
        guard pictureDrag != nil else { return }
        pictureDrag = nil
        setNeedsDisplay(visibleRect)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag = pictureDrag else { super.mouseDragged(with: event); return }
        _ = autoscroll(with: event)
        drag.update(at: convert(event.locationInWindow, from: nil), in: self)
        pictureDrag = drag
        setNeedsDisplay(visibleRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag = pictureDrag else { super.mouseUp(with: event); return }
        cancelPictureDrag()
        (delegate as? MarkdownSession)?.finishPictureDrag(drag)
    }

    override func cancelOperation(_ sender: Any?) {
        if pictureDrag != nil { cancelPictureDrag(); return }
        super.cancelOperation(sender)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        wiki.hover(convert(event.locationInWindow, from: nil), in: self)
    }

    override func mouseExited(with event: NSEvent) {
        wiki.endHover()
        super.mouseExited(with: event)
    }

    private func handleModifiedReturn(_ event: NSEvent) -> Bool {
        guard let key = event.charactersIgnoringModifiers, MarkdownLayout.returnKeys.contains(key),
              let session = delegate as? MarkdownSession else { return false }
        switch event.modifierFlags.intersection(MarkdownLayout.historyModifiers) {
        case .shift: return session.continueLine(.lineBreak)
        case .command: return session.exitCode()
        default: return false
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleModifiedReturn(event) { super.keyDown(with: event) }
    }

    override func deleteBackward(_ sender: Any?) {
        if (delegate as? MarkdownSession)?.continueLine(.backspace) == true { return }
        super.deleteBackward(sender)
    }

    override func insertTab(_ sender: Any?) {
        if (delegate as? MarkdownSession)?.indentList(outdent: false) == true { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if (delegate as? MarkdownSession)?.indentList(outdent: true) == true { return }
        super.insertBacktab(sender)
    }

    override func insertNewline(_ sender: Any?) {
        if (delegate as? MarkdownSession)?.continueLine() == true { return }
        super.insertNewline(sender)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        selectionTools.dismiss()
        wiki.dismiss()
        typography.suspend()
        updatingMark = true
        defer { updatingMark = false }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        super.unmarkText()
        didUnmark?()
    }
}

struct MarkdownCanvas: NSViewRepresentable {
    @Binding var text: String
    let session: MarkdownSession
    let active: Bool
    let live: Bool
    let theme: DocumentTheme
    let viewport: CGSize
    var pictures = PictureSet.empty
    @Environment(\.isEnabled) private var enabled
    @EnvironmentObject private var workspace: Workspace

    func makeCoordinator() -> MarkdownSession { session }

    func makeNSView(context: Context) -> NSScrollView {
        // A zero-width TextKit container can lay out a long document one
        // glyph per line before SwiftUI supplies the real width. Size the
        // empty container first, including during a collapsed preview.
        let width = viewport.width.isFinite && viewport.width > MarkdownLayout.inset + MarkdownLayout.inset
            ? viewport.width : WritingLayout.columnWidth
        let height = viewport.height.isFinite && viewport.height > .zero ? viewport.height : WritingLayout.pointSize
        let scroll = MarkdownScrollView(frame: NSRect(origin: .zero, size: NSSize(width: width, height: height)))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let view = MarkdownTextView(frame: scroll.contentView.bounds)
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
            .mouseMoved, .mouseEnteredAndExited], owner: view, userInfo: nil))
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.allowsUndo = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = .zero
        view.textContainerInset = NSSize(width: MarkdownLayout.inset, height: MarkdownLayout.inset)
        view.drawsBackground = false
        view.font = .systemFont(ofSize: WritingLayout.pointSize)
        view.textColor = .labelColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = MarkdownLayout.lineGap
        view.defaultParagraphStyle = paragraph
        view.setAccessibilityLabel("Markdown 正文")
        scroll.documentView = view
        view.string = text
        context.coordinator.restorePosition(in: view, scroll: scroll)
        view.delegate = context.coordinator
        view.didUnmark = { [weak session] in session?.commit() }
        context.coordinator.view = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if active { context.coordinator.view?.pictures = pictures }
        context.coordinator.wikiWorkspace = active && enabled ? workspace : nil
        context.coordinator.update(binding: $text, active: active && enabled, theme: theme, live: live,
                                   visible: active)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: MarkdownSession) {
        coordinator.view?.wiki.dismiss()
        coordinator.wikiWorkspace = nil
        coordinator.view?.selectionTools.dismiss()
        coordinator.view?.typography.stop()
        coordinator.view?.delegate = nil
        coordinator.view?.didUnmark = nil
        coordinator.view = nil
    }
}

@MainActor final class MarkdownSession: NSObject, ObservableObject, NSTextViewDelegate {
    weak var wikiWorkspace: Workspace?
    @Published var mode = WritingMode.live
    @Published var focused = false
    @Published var showingOutline = false
    @Published var wide = false
    private var initialPosition: EditorPosition?

    convenience init(restoring position: EditorPosition?) {
        self.init()
        guard let position else { return }
        mode = position.mode
        focused = position.focused
        showingOutline = position.showingOutline
        wide = position.wide
        initialPosition = position
    }

    func restorePosition(in view: MarkdownTextView, scroll: MarkdownScrollView) {
        guard let position = initialPosition else { return }
        initialPosition = nil
        scroll.prepare(position, in: view)
    }

    weak var view: MarkdownTextView? {
        didSet {
            if view !== oldValue {
                writingRevision = UUID()
                canvasHidden = false
            }
        }
    }
    private var canvasHidden = false
    private(set) var writingRevision = UUID()
    private var binding: Binding<String>?
    private var requestedTheme: DocumentTheme = .standard
    private var requestedLive = false
    private var updating = false
    private var lookup: MarkdownLookup?
    @Published private(set) var composing = false
    @Published var writing: WritingTextSelection? {
        didSet { if writing != nil { view?.selectionTools.dismiss() } }
    }
    @Published var table: MarkdownTableRequest? {
        didSet { if table != nil { view?.selectionTools.dismiss() } }
    }
    @Published private(set) var finding = false
    @Published private(set) var issue: String?
    @Published private var index = 0
    @Published var query = "" { didSet { search() } }
    @Published var matchCase = false { didSet { search() } }
    @Published var replacement = ""

    var hasPendingInput: Bool {
        composing || view?.updatingMark == true || view?.hasMarkedText() == true || view?.inlineTable.active == true
    }

    var count: Int { lookup?.hits.count ?? 0 }
    var counter: String { count == 0 ? "0" : "\(index + 1)/\(count)" }

    private func updateTheme() {
        guard !canvasHidden else { return }
        if view?.applyTheme(requestedTheme) == true && finding { highlight(scroll: false) }
    }

    private func render() {
        guard !canvasHidden, let view else { return }
        view.typography.update(view, live: requestedLive, finding: finding)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !canvasHidden, let view, notification.object as? MarkdownTextView === view else { return }
        view.wiki.selectionChanged(in: view)
        if let scroll = view.enclosingScrollView as? MarkdownScrollView,
           scroll.pending?.selection != view.selectedRange() { scroll.cancelRestore() }
        view.selectionTools.dismiss()
        guard !updating else { return }
        view.typography.reveal(in: view)
        if requestedLive { view.selectionTools.schedule(in: view, revision: writingRevision) }
    }

    // Visited tabs stay mounted for native undo and selection. Only a visible
    // canvas (including a temporarily read-only one) needs to reconcile text.
    func update(binding: Binding<String>, active: Bool, theme: DocumentTheme, live: Bool = false,
                visible: Bool = true) {
        guard let view else { return }
        self.binding = binding
        guard visible else {
            if !canvasHidden {
                canvasHidden = true
                // The cell owns a checked source + selection snapshot. Its
                // revision must survive hiding so the value can still commit
                // after recovery. A changed body still invalidates it below.
                if !view.inlineTable.active { writingRevision = UUID() }
                view.wiki.dismiss()
                view.selectionTools.dismiss()
                view.typography.stop()
            }
            guard view.isEditable, !hasPendingInput else { return }
            if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
            view.isEditable = false
            return
        }
        canvasHidden = false
        if !active || live != requestedLive { view.wiki.dismiss() }
        else { view.wiki.validate(in: self) }
        if !active || !live || requestedTheme != theme { view.selectionTools.dismiss() }
        if live != requestedLive {
            MarkdownLayout.log.debug("Instant Markdown layout enabled: \(live, privacy: .public)")
        }
        requestedLive = live
        defer { render() }
        requestedTheme = theme
        updateTheme()
        if !active && view.isEditable { writingRevision = UUID() }
        if !active && view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        defer { if view.isEditable != active { view.isEditable = active } }
        guard !view.hasMarkedText(), !view.updatingMark else { return }
        let next = binding.wrappedValue
        guard !view.string.utf8.elementsEqual(next.utf8) else { return }
        writingRevision = UUID()
        let full = NSRange(location: 0, length: view.string.utf16.count)
        let end = NSRange(location: next.utf16.count, length: 0)
        updating = true
        defer { updating = false }
        let edit = MarkdownEdit(range: full, replacement: next, selection: end)
        if !view.isEditable { view.isEditable = true }
        do {
            try apply(edit, label: MarkdownLayout.undoName, focus: false)
        } catch {
            view.undoManager?.removeAllActions()
            view.string = next
            view.setSelectedRange(end)
        }
        DispatchQueue.main.async { [weak self] in self?.search(scroll: false) }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString string: String?) -> Bool {
        guard !updating, let view, !view.updatingMark, !view.hasMarkedText(), let string else { return true }
        do {
            let body = textView.string as NSString
            guard range.location >= 0, range.location <= body.length, range.length >= 0,
                  range.length <= body.length - range.location, string.utf8.count <= Policy.maxRecord
            else { throw MarkdownPolicy.limit }
            try MarkdownPolicy.validate(body.replacingCharacters(in: range, with: string))
            return true
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected invalid editor input")
            return false
        }
    }

    func textDidChange(_ notification: Notification) {
        (view?.enclosingScrollView as? MarkdownScrollView)?.cancelRestore()
        view?.selectionTools.dismiss()
        view?.wiki.dismiss()
        writingRevision = UUID()
        commit()
    }

    func commit() {
        guard let view, let binding, !updating else { return }
        let marked = view.hasMarkedText() || view.updatingMark
        if composing != marked { composing = marked }
        if !marked { updateTheme() }
        defer { if !marked { render() } }
        guard !marked, !view.string.utf8.elementsEqual(binding.wrappedValue.utf8) else { return }
        do {
            try MarkdownPolicy.validate(view.string)
            issue = nil
            binding.wrappedValue = view.string
            if !finding, wikiWorkspace != nil { view.wiki.changed(in: view) }
            if finding { search(scroll: false) }
        } catch {
            updating = true
            defer { updating = false }
            view.undoManager?.removeAllActions()
            view.string = binding.wrappedValue
            MarkdownLayout.log.info("Restored committed editor text after rejected input")
            issue = error.localizedDescription
        }
    }

    var writingTarget: MarkdownTextView? {
        guard !canvasHidden, let view, let binding, view.isEditable, view.delegate === self,
              !view.hasMarkedText(), !view.updatingMark,
              view.string.utf8.elementsEqual(binding.wrappedValue.utf8) else { return nil }
        return view
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let view, textView === view, !hasPendingInput else { return false }
        return view.wiki.handle(selector, in: view)
    }

    @discardableResult
    func pasteImage(from board: NSPasteboard, at insertion: Int? = nil) -> Bool {
        guard ImagePaste.accepts(board) else { return false }
        do {
            guard let view = writingTarget, view.selectedRanges.count == ImagePaste.single,
                  let workspace = wikiWorkspace, let editor = workspace.activeEditor,
                  editor.markdown === self, wikiSource() != nil else { throw MarkdownPolicy.stale }
            guard let candidate = try ImagePaste.read(board) else { return false }
            let path: String
            let stored = editor.original.sources.first { $0.digest == candidate.digest }
            if let stored, let existing = NoteImage.path(for: stored) {
                guard !editor.input.removedIDs.contains(stored.id) else { throw NoteImage.inUse }
                path = existing
            } else {
                let image = editor.knownPaste(candidate.digest) ?? candidate
                guard editor.available > .zero || editor.input.pasted.contains(where: { $0.digest == image.digest })
                else { throw NoteImage.tooMany }
                path = image.path
            }
            let selection = insertion.map { NSRange(location: $0, length: .zero) } ?? view.selectedRange()
            let edit = try ImagePaste.edit(path: path, in: view.string, selection: selection)
            if stored == nil { try editor.rememberPaste(candidate) }
            try apply(edit, label: insertion == nil ? ImagePaste.title : PictureEditing.drop)
            issue = nil
            MarkdownLayout.log.info("Inserted local image, bytes: \(candidate.bytes.count, privacy: .public)")
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.warning("Image paste rejected")
            return insertion == nil
        }
        return true
    }

    func performCodeAction(_ action: MarkdownCodeAction.Action) {
        guard let view = writingTarget, !hasPendingInput, !finding, requestedLive,
              let block = view.typography.plan?.codeBlocks.first(where: {
                  NSLocationInRange(view.selectedRange().location, $0.range)
              }) else {
            wikiWorkspace?.notify("请先将光标放在完整的代码块内。")
            return
        }
        editCode(.init(revision: writingRevision, opening: block.opening, action: action))
    }

    func editCode(_ request: MarkdownCodeAction.Request, pasteboard: NSPasteboard = .general) {
        do {
            guard let view = writingTarget, !hasPendingInput, requestedLive, !finding,
                  writingRevision == request.revision,
                  let block = try LiveMarkdown(view.string).codeBlocks.first(where: { $0.opening == request.opening })
            else { throw MarkdownPolicy.stale }
            switch request.action {
            case .copy:
                let value = try MarkdownCodeAction.body(in: view.string, block: block)
                guard !value.isEmpty else { return }
                pasteboard.clearContents()
                guard pasteboard.setString(value, forType: .string) else { throw Problem("未能复制代码。") }
                wikiWorkspace?.notify("已复制代码")
            case .language(let language):
                guard language != (block.language ?? "") else { return }
                let edit = try MarkdownCodeAction.change(in: view.string, block: block, to: language,
                                                         selection: view.selectedRange())
                try apply(edit, label: MarkdownCodeAction.choose, revealSelection: false)
            }
            issue = nil
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected stale or invalid code action")
        }
    }

    func finishPictureDrag(_ drag: PictureDrag) {
        guard let view = writingTarget, !hasPendingInput, requestedLive, !finding, writingRevision == drag.revision,
              view.typography.pictures.contains(where: { $0.range == drag.range }) else { return }
        do {
            try MarkdownPolicy.check(drag.range, in: view.string)
            switch drag.operation {
            case .select: view.setSelectedRange(drag.range)
            case .width(let width):
                resizePicture(.init(revision: drag.revision, range: drag.range, width: width))
            case .move(let offset, _):
                guard let edit = try PictureEditing.move(in: view.string, range: drag.range, before: offset) else { return }
                try apply(edit, label: PictureDrag.move)
                MarkdownLayout.log.info("Moved inline picture")
            }
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected picture move")
        }
    }

    func resizePicture(_ request: PictureEditing.Request) {
        do {
            guard let view = writingTarget, !hasPendingInput,
                  let picture = view.typography.pictures.first(where: { $0.range == request.range }),
                  picture.displayWidth != request.width else { return }
            try apply(request.edit(in: view.string, revision: writingRevision), label: PictureEditing.resize)
            issue = nil
            MarkdownLayout.log.info("Updated inline picture width")
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.warning("Picture resize rejected")
        }
    }

    func wikiSource() -> MarkdownWiki? {
        guard let model = wikiWorkspace, model.panel == nil, !model.inProgress, !model.leavingEditors,
              let editor = model.activeEditor, editor.markdown === self, !editor.isReadOnly,
              !editor.closing, !editor.sourceChanged, mode != .preview,
              let library = model.writable.first(where: { $0.id == editor.key.library })?.library,
              editor.acceptsCommandTarget(library),
              library.documents.contains(where: { $0.id == editor.original.id }) == editor.existing
        else { return nil }
        return MarkdownWiki(original: editor.original, library: library)
    }

    func startWiki() {
        guard let view = writingTarget, view.selectedRanges.count == 1, !finding, wikiSource() != nil else { return }
        do {
            let range = view.selectedRange()
            try MarkdownPolicy.check(range, in: view.string)
            let selected = (view.string as NSString).substring(with: range)
            guard (try? MarkdownPolicy.field(selected)) != nil else { throw MarkdownWikiPolicy.blocked }
            let token = MarkdownWikiPolicy.opening + selected
            let edit = MarkdownEdit(range: range, replacement: token,
                                    selection: NSRange(location: range.location + token.utf16.count, length: .zero))
            let body = try edit.applying(to: view.string)
            guard MarkdownWikiQuery(in: body, selection: edit.selection) != nil else { throw MarkdownWikiPolicy.blocked }
            try apply(edit, label: MarkdownWikiPolicy.action)
        } catch { issue = error.localizedDescription }
    }

    func insertWiki(_ item: MarkdownWiki.Item, request: MarkdownWikiQuery, in source: MarkdownWiki) {
        guard let view = writingTarget, view.selectedRanges.count == 1, !hasPendingInput,
              !finding, mode != .preview, writing == nil, table == nil else { return }
        do {
            let edit = try source.edit(item, request: request, body: view.string, selection: view.selectedRange())
            try apply(edit, label: MarkdownWikiPolicy.action)
            MarkdownLayout.log.info("Inserted a document link in Markdown")
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected a stale or ambiguous Markdown link")
        }
    }

    func cancelWriting() {
        writing = nil
        writingRevision = UUID()
        if issue == AppleWritingUI.selectionHint { issue = nil }
    }

    func writingSelection() -> WritingTextSelection? {
        guard let view = writingTarget else {
            issue = view?.hasMarkedText() == true || view?.updatingMark == true
                ? MarkdownPolicy.composition.localizedDescription : AppleWritingUI.stale.localizedDescription
            return nil
        }
        guard view.selectedRanges.count == 1,
              let selection = WritingTextSelection(in: view.string, range: view.selectedRange(), revision: writingRevision)
        else { issue = AppleWritingUI.selectionHint; return nil }
        issue = nil
        return selection
    }

    func isCurrent(_ selection: WritingTextSelection) -> Bool {
        guard let view = writingTarget, view.selectedRanges.count == 1 else { return false }
        return selection.matches(view.string, range: view.selectedRange(), revision: writingRevision)
    }

    func applyWritingResult(_ text: String, to selection: WritingTextSelection) throws {
        guard let view, isCurrent(selection) else { throw AppleWritingUI.stale }
        try AppleWritingPolicy.validateInput(selection.text)
        try AppleWritingPolicy.validateResult(text, context: .markdown)
        guard !selection.text.utf8.elementsEqual(text.utf8) else { return }
        let range = NSRange(location: selection.range.location, length: text.utf16.count)
        let edit = MarkdownEdit(range: selection.range, replacement: text, selection: range)
        _ = try edit.applying(to: view.string)
        try apply(edit, label: MarkdownLayout.writingName, focus: false)
        MarkdownLayout.log.info("Applied confirmed writing result to Markdown selection")
    }

    func openTable(at hit: MarkdownGrid.Hit? = nil) {
        guard table == nil, writing == nil else { return }
        do {
            guard !hasPendingInput else { throw MarkdownPolicy.composition }
            guard let view = writingTarget, view.selectedRanges.count == 1 else { throw MarkdownPolicy.stale }
            let body = view.string, selection = view.selectedRange()
            try MarkdownPolicy.check(selection, in: body)
            let parsed = try MarkdownTable.parse(body)
            let existing = parsed.first { table in
                if let hit { return hit.range == table.range }
                return selection.location >= table.range.location && NSMaxRange(selection) <= NSMaxRange(table.range)
            }
            if let hit {
                guard let existing, requestedLive, existing.rows.indices.contains(hit.cell.row),
                      existing.alignments.indices.contains(hit.cell.column) else { throw TableEditorPolicy.stale }
            }
            guard existing != nil || selection.length == .zero else { throw TableEditorPolicy.selection }
            issue = nil
            let cell = hit?.cell ?? existing?.cell(at: selection.location, in: body) ?? .first
            table = MarkdownTableRequest(revision: writingRevision, source: body, selection: selection,
                                         table: existing, cell: cell)
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected opening Markdown table")
        }
    }

    func applyTable(_ draft: MarkdownTableDraft, to request: MarkdownTableRequest) throws {
        guard !hasPendingInput else { throw MarkdownPolicy.composition }
        guard let view = writingTarget, table?.id == request.id, writingRevision == request.revision,
              view.selectedRanges.count == 1, view.selectedRange() == request.selection,
              view.string.utf8.elementsEqual(request.source.utf8) else { throw TableEditorPolicy.stale }
        let replacing = request.table
        if let change = try draft.edit(in: request.source, selection: replacing?.range ?? request.selection,
                                       replacing: replacing) {
            try applyTableChange(change, replacing: replacing != nil, in: view)
            MarkdownLayout.log.info("Applied Markdown table rows: \(draft.rows.count, privacy: .public), columns: \(draft.alignments.count, privacy: .public)")
        }
        table = nil
    }

    func reportInlineTable(_ problem: Error?) {
        issue = problem?.localizedDescription
    }

    func applyTableChange(_ change: MarkdownEdit, replacing: Bool, in view: MarkdownTextView) throws {
        // The post-edit caret sits beyond the grid. Revealing it after
        // editing a header would scroll a tall table out of view.
        let scroll = replacing ? view.enclosingScrollView : nil
        let origin = scroll?.contentView.bounds.origin
        try apply(change, label: replacing ? TableEditorPolicy.update : TableEditorPolicy.insert,
                  focus: false, revealSelection: !replacing)
        if let scroll, let origin {
            // After the text mutation TextKit still has the replacement's
            // temporary height. Settle the grid before restoring the clip.
            if let container = view.textContainer, view.typography.plan != nil {
                view.layoutManager?.ensureLayout(for: container)
            }
            let clip = scroll.contentView
            let y = max(.zero, min(origin.y, view.bounds.height - clip.bounds.height))
            let target = NSPoint(x: origin.x, y: y)
            if clip.bounds.origin != target {
                clip.scroll(to: target)
                scroll.reflectScrolledClipView(clip)
            }
        }
    }

    func indentList(outdent: Bool) -> Bool {
        guard requestedLive, !hasPendingInput, let view = writingTarget, view.selectedRanges.count == 1 else { return false }
        do {
            let selection = view.selectedRange()
            guard let edit = try MarkdownListIndent.edit(in: view.string, selection: selection, outdent: outdent)
            else {
                // A native Tab would replace a mixed multiline selection with a single tab.
                guard selection.length > .zero else { return false }
                let value = (view.string as NSString).substring(with: selection)
                if value.contains(where: \.isNewline) {
                    wikiWorkspace?.notify("请只选中连续列表项后调整缩进。")
                    return true
                }
                return false
            }
            try apply(edit, label: outdent ? "减少列表缩进" : "增加列表缩进")
            MarkdownLayout.log.debug("Changed list indentation")
        } catch {
            issue = error.localizedDescription
        }
        return true
    }

    func continueLine(_ action: MarkdownContinuation.Action = .newline) -> Bool {
        guard requestedLive, !hasPendingInput, let view = writingTarget, view.selectedRanges.count == 1 else { return false }
        let selection = view.selectedRange()
        do {
            if action == .newline, let edit = try MarkdownFenceInput.edit(in: view.string, selection: selection) {
                try apply(edit, label: MarkdownLayout.startCodeName)
                view.rememberCaret(edit.selection, restoreOnUndo: false)
                MarkdownLayout.log.debug("Inserted Markdown code line")
                return true
            }
            if action == .newline, let edit = try MarkdownCodeAction.newline(in: view.string, selection: selection),
               try MarkdownFenceInput.isCode(in: view.string, selection: selection) {
                try apply(edit, label: MarkdownLayout.lineBreakName)
                return true
            }
            guard let edit = try MarkdownContinuation.edit(in: view.string, selection: selection, action: action)
            else { return false }
            let label = switch action {
            case .backspace: MarkdownLayout.removeMarkerName
            case .lineBreak: MarkdownLayout.lineBreakName
            case .newline: MarkdownLayout.continuationName
            }
            if edit.range.length > .zero {
                view.breakUndoCoalescing()
                view.rememberCaret(selection, restoreOnUndo: true)
            }
            try apply(edit, label: label)
            MarkdownLayout.log.debug("Applied Markdown structural edit")
        } catch {
            MarkdownLayout.log.info("Rejected Markdown continuation")
            // Never prevent native deletion from repairing oversized input.
            if action == .backspace { return false }
            issue = error.localizedDescription
        }
        return true
    }

    func exitCode() -> Bool {
        guard requestedLive, !hasPendingInput, let view = writingTarget, view.selectedRanges.count == 1 else { return false }
        do {
            guard let edit = try MarkdownFenceInput.exit(in: view.string, selection: view.selectedRange())
            else { return false }
            if edit.replacement.isEmpty {
                view.breakUndoCoalescing()
                view.setSelectedRange(edit.selection)
                view.scrollRangeToVisible(edit.selection)
            } else {
                try apply(edit, label: MarkdownLayout.exitCodeName)
                view.rememberCaret(edit.selection, restoreOnUndo: false)
            }
            MarkdownLayout.log.debug("Exited Markdown code block")
        } catch {
            issue = error.localizedDescription
            MarkdownLayout.log.info("Rejected Markdown code block exit")
        }
        return true
    }

    func toggleTask(at prefix: NSRange) {
        guard requestedLive, let view = writingTarget, view.selectedRanges.count == 1 else { return }
        do {
            let text = view.string
            try MarkdownPolicy.check(prefix, in: text)
            guard let item = try ChecklistParser.tasks(in: text).first(where: {
                NSLocationInRange($0.markerRange.location, prefix)
            }) else { throw ChecklistSyntax.stale }
            let next = try item.toggled(in: text)
            let replacement = (next as NSString).substring(with: item.markerRange)
            let edit = MarkdownEdit(range: item.markerRange, replacement: replacement, selection: view.selectedRange())
            _ = try edit.applying(to: text)
            // Clicking a task after scrolling must not jump back to a
            // distant insertion point or change the selected text.
            try apply(edit, label: MarkdownLayout.toggleName, revealSelection: false)
            MarkdownLayout.log.debug("Toggled Markdown task in editor")
        } catch { issue = error.localizedDescription }
    }

    func format(_ item: MarkdownFormat) {
        guard let view, view.isEditable, view.inlineTable.finish() else { return }
        do {
            guard view.selectedRanges.count == 1 else { throw MarkdownPolicy.stale }
            let change = try item.edit(in: view.string, selection: view.selectedRange())
            if !(view.string as NSString).substring(with: change.range).utf8.elementsEqual(change.replacement.utf8) {
                try apply(change, label: MarkdownLayout.formatName)
            } else {
                issue = nil
            }
        } catch { issue = error.localizedDescription }
    }

    private func apply(_ edit: MarkdownEdit, label: String, focus: Bool = true,
                       revealSelection: Bool = true) throws {
        guard let view, view.isEditable, let storage = view.textStorage else { throw MarkdownPolicy.stale }
        guard !view.hasMarkedText(), !view.updatingMark else { throw MarkdownPolicy.composition }
        if focus { view.window?.makeFirstResponder(view) }
        view.breakUndoCoalescing()
        guard view.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { throw MarkdownPolicy.stale }
        storage.replaceCharacters(in: edit.range, with: edit.replacement)
        view.didChangeText()
        view.setSelectedRange(edit.selection)
        if revealSelection { view.scrollRangeToVisible(edit.selection) }
        view.undoManager?.setActionName(label)
        view.breakUndoCoalescing()
    }

    func startSearch() {
        guard let view, view.inlineTable.finish() else { return }
        view.wiki.dismiss()
        (view.enclosingScrollView as? MarkdownScrollView)?.cancelRestore()
        view.selectionTools.dismiss()
        finding = true
        render()
        let selection = view.selectedRange()
        if selection.length > 0, selection.length <= MarkdownPolicy.fieldBytes,
           (try? MarkdownPolicy.check(selection, in: view.string)) != nil {
            let value = (view.string as NSString).substring(with: selection)
            if (try? MarkdownPolicy.field(value)) != nil { query = value; return }
        }
        search()
    }

    func endSearch() {
        finding = false
        render()
        clearHighlight()
        issue = nil
        view?.window?.makeFirstResponder(view)
    }

    func step(forward: Bool) {
        guard count > 0 else { return }
        index = (index + (forward ? 1 : count - 1)) % count
        highlight(scroll: true)
    }

    func replace(all: Bool) {
        guard let view, let lookup, view.isEditable else { return }
        do {
            let change = try lookup.replace(in: view.string, at: all ? nil : index, with: replacement)
            try apply(change, label: MarkdownLayout.replaceName)
            search()
            let total = all ? lookup.hits.count : 1
            MarkdownLayout.log.info("Replaced editor matches: \(total, privacy: .public)")
        } catch { issue = error.localizedDescription }
    }

    private func search(scroll: Bool = true) {
        guard finding, let view else { return }
        clearHighlight()
        issue = nil
        lookup = nil
        index = 0
        guard !query.isEmpty else { return }
        do {
            let result = try MarkdownLookup(in: view.string, query: query, matchCase: matchCase)
            lookup = result
            index = result.first(atOrAfter: view.selectedRange().location)
            highlight(scroll: scroll)
        } catch { issue = error.localizedDescription }
    }

    private func clearHighlight() {
        guard let view, let manager = view.layoutManager else { return }
        let range = NSRange(location: 0, length: view.string.utf16.count)
        manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
    }

    private func highlight(scroll: Bool) {
        guard let view, let lookup, lookup.hits.indices.contains(index) else { return }
        let hit = lookup.hits[index]
        guard !view.hasMarkedText(), (try? MarkdownPolicy.check(hit, in: view.string)) != nil else { return }
        clearHighlight()
        if let palette = view.theme.palette {
            view.layoutManager?.addTemporaryAttributes([.foregroundColor: palette.selectionText,
                                                       .backgroundColor: palette.selection], forCharacterRange: hit)
        } else {
            let color = NSColor.systemOrange.withAlphaComponent(MarkdownLayout.highlightOpacity)
            view.layoutManager?.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: hit)
        }
        if scroll { view.scrollRangeToVisible(hit) }
    }
}
