import AppKit
import IsleCore
import OSLog
import SwiftUI

private enum AppleWritingLayout {
    static let width: CGFloat = 644, height: CGFloat = 456, margin: CGFloat = 20, editorInset: CGFloat = 12
    static let fontSize: CGFloat = 15, iconSize: CGFloat = 21
    static let draft = "临时草稿", restore = "还原草稿", open = "打开写作工具", retry = "重新检测"
    static let privacy = "仅将草稿交给系统写作工具。选择千问等扩展时，文字可能发送给第三方。"
    static let progress = "系统正在处理，请先完成或取消本次修改。"
    static let disabled = "Apple 智能扩展已关闭。"
    static let countSeparator = " / "
    static let attachmentTimeout: Duration = .seconds(2)
    static let attachmentInterval: Duration = .milliseconds(40)
}

/// A private undo history cannot affect the parent Markdown or report editor.
private final class DraftTextView: NSTextView {
    private let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

private struct WritingEditor: NSViewRepresentable {
    let session: AppleWritingSession
    @Environment(\.paperStyle) private var style

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = DraftTextView(frame: .zero)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: AppleWritingLayout.editorInset, height: AppleWritingLayout.editorInset)
        view.textContainer?.lineFragmentPadding = .zero
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .systemFont(ofSize: AppleWritingLayout.fontSize)
        view.textColor = Ink.native(Ink.primary, style: style)
        view.insertionPointColor = Ink.native(Ink.accent, style: style)
        view.setAccessibilityLabel(AppleWritingLayout.draft)
        if #available(macOS 15.0, *) {
            view.allowedWritingToolsResultOptions = .plainText
        }
        session.attach(view)
        scroll.documentView = view
        return scroll
    }

    // AppKit owns all provisional replacements, undo, selection and IME state.
    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? NSTextView)?.delegate = nil
    }
}

struct AppleWritingSheet: View {
    private typealias UI = AppleWritingLayout
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appleWritingEnabled) private var enabled
    @StateObject private var session: AppleWritingSession
    @UIState private var tools: AppleIntelligenceStatus.Tools?
    @UIState private var pendingOpening: Bool
    let context: AppleWritingContext
    let isCurrent: () -> Bool
    let verifySource: (() throws -> Void)?
    let apply: ((String) throws -> Void)?

    init(context: AppleWritingContext, text: String, openAutomatically: Bool = false,
         isCurrent: @escaping () -> Bool, verifySource: (() throws -> Void)? = nil,
         apply: ((String) throws -> Void)? = nil) {
        self.context = context
        self.isCurrent = isCurrent
        self.verifySource = verifySource
        self.apply = apply
        _pendingOpening = UIState(initialValue: openAutomatically)
        _session = StateObject(wrappedValue: AppleWritingSession(text: text))
    }

    private var current: Bool { enabled && isCurrent() }
    private var changed: Bool { !session.draft.utf8.elementsEqual(session.original.utf8) }
    private var inputIssue: String? {
        do { try AppleWritingPolicy.validateInput(session.draft); return nil }
        catch { return error.localizedDescription }
    }
    private var valid: Bool { inputIssue == nil }
    private var canApply: Bool {
        current && !session.busy && (context == .reading || changed) &&
            (try? AppleWritingPolicy.validateResult(session.draft, context: context)) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                Image(systemName: AppleWritingUI.symbol).font(.system(size: UI.iconSize)).foregroundStyle(Ink.accent)
                Text(AppleWritingUI.heading).font(.title2.weight(.semibold))
                Text(context.heading).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
                if current && session.inputError == nil {
                    if tools == .available {
                        Button(UI.open) { openTools() }
                            .disabled(!valid || session.busy).themedPrimary()
                    } else {
                        Button(UI.retry) { refresh() }
                    }
                }
            }
            Divider()
            if !current || session.inputError != nil {
                BlankState(symbol: AppleWritingUI.symbol, title: context.heading,
                           detail: !enabled ? UI.disabled : (session.inputError ?? AppleWritingUI.stale.message))
            } else {
                Text(context.guidance).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(UI.draft).fontWeight(.medium)
                    Text(String(session.draft.count) + UI.countSeparator + String(context.limit))
                        .monospacedDigit().foregroundStyle(session.draft.count > context.limit ? Color.red : Ink.secondary)
                    Spacer()
                    Button(UI.restore) { perform { try session.restore() } }
                        .disabled(!changed || session.busy).controlSize(.small)
                }.font(.callout)
                WritingEditor(session: session)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: PaperLayout.cornerRadius))
                    .overlay { RoundedRectangle(cornerRadius: PaperLayout.cornerRadius).strokeBorder(Ink.edge) }
                status
            }
            HStack(spacing: MistLayout.interval) {
                Spacer()
                Button(PlannerLayout.cancel, role: .cancel) { pendingOpening = false; dismiss() }
                    .keyboardShortcut(.cancelAction)
                if current && session.inputError == nil {
                    Button(context.action) { finish() }.disabled(!canApply)
                }
            }
        }
        .padding(UI.margin)
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary).mistSheet()
        .onAppear { refresh() }
        .task { await openWhenReady() }
        .onChange(of: enabled) { _, active in if !active { pendingOpening = false; dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
            if let issue = session.issue {
                Text(issue).foregroundStyle(.red)
            } else if session.busy {
                Text(UI.progress)
            } else if let tools, tools != .available {
                Text(tools.label)
            } else if !valid {
                Text(inputIssue ?? AppleWritingUI.invalid.message)
            }
            Text(UI.privacy)
        }.font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() {
        guard enabled else { return }
        tools = AppleIntelligenceStatus.writingTools()
    }

    // A sheet may appear before its AppKit document view has a window.
    // Only a direct request from the report toolbar arms this one-shot action.
    @MainActor private func openWhenReady() async {
        guard pendingOpening else { return }
        defer { pendingOpening = false }
        guard current, session.inputError == nil, AppleIntelligenceStatus.writingTools() == .available else { return }
        let deadline = ContinuousClock.now + UI.attachmentTimeout
        while !Task.isCancelled && pendingOpening && current && !changed && !session.busy {
            if let editor = session.editor, let window = editor.window,
               window.isVisible, !window.isMiniaturized, !editor.isHiddenOrHasHiddenAncestor,
               !editor.visibleRect.isEmpty {
                openTools()
                return
            }
            guard ContinuousClock.now < deadline else {
                session.issue = AppleWritingUI.unavailable.message
                Desktop.log.warning("Writing editor did not become visible in time")
                return
            }
            do { try await Task.sleep(for: UI.attachmentInterval) } catch { return }
        }
    }

    private func openTools() {
        pendingOpening = false
        perform {
            guard current else { throw AppleWritingUI.stale }
            try verifySource?()
            try session.present(isCurrent: { current })
        }
    }

    private func perform(_ action: () throws -> Void) {
        session.issue = nil
        do { try action() }
        catch {
            session.issue = error.localizedDescription
            Desktop.log.warning("Writing draft action refused in \(context.rawValue, privacy: .public)")
        }
    }

    private func finish() {
        perform {
            let value = try session.result(context: context, isCurrent: { current })
            if context == .reading {
                let board = NSPasteboard.general
                board.clearContents()
                guard board.setString(value, forType: .string) else { throw AppleWritingUI.copyError }
            } else {
                guard let apply else { throw AppleWritingUI.stale }
                try apply(value)
            }
            Desktop.log.info("Writing draft confirmed in \(context.rawValue, privacy: .public)")
            dismiss()
        }
    }
}
