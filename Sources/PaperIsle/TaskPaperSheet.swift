import AppKit
import SwiftUI
import IsleCore
import OSLog

/// A transient scratch buffer. It has no workspace, host or pasteboard reader.
@MainActor
final class TaskPaperSession: NSObject, ObservableObject, NSTextViewDelegate {
    typealias Format = TaskPaperDocument.Format
    private typealias UI = TaskPaperSheet.UI

    struct Preview: Sendable, Identifiable {
        let id: UUID
        let output: String
        let rows: Int
        let warnings: [String]
    }

    @Published private(set) var source = Format.markdown
    @Published private(set) var input = ""
    @Published private(set) var preview: Preview?
    @Published private(set) var issue: String?
    @Published private(set) var copied = false
    @Published private var request: UUID?
    private var work: Task<Void, Never>?
    private weak var editor: NSTextView?
    var target: Format { source == .markdown ? .taskPaper : .markdown }
    var busy: Bool { request != nil }

    deinit { work?.cancel() }

    func select(_ format: Format) {
        guard source != format else { return }
        invalidate()
        source = format
    }

    func invalidate() {
        request = nil
        work?.cancel()
        work = nil
        preview = nil
        issue = nil
        copied = false
    }

    func attach(_ view: NSTextView) {
        editor = view
        view.string = input
        view.delegate = self
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange,
                  replacementString value: String?) -> Bool {
        guard textView === editor else { return false }
        let text = textView.string, limit = TaskPaperDocument.inputLimit
        let count = value?.utf8.count ?? .zero
        guard count <= limit, text.utf8.count <= limit,
              (try? MarkdownPolicy.check(range, in: text)) != nil, let span = Range(range, in: text),
              text.utf8.count - text[span].utf8.count + count <= limit else {
            invalidate()
            issue = UI.limit
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView, view === editor else { return }
        invalidate()
        guard view.string.utf8.count <= TaskPaperDocument.inputLimit else {
            view.string = input
            view.undoManager?.removeAllActions()
            issue = UI.limit
            return
        }
        input = view.string
    }

    private var current: Bool {
        guard let editor else { return true }
        return !editor.hasMarkedText() && editor.string.utf8.elementsEqual(input.utf8)
    }

    @discardableResult
    func convert() -> Task<Void, Never>? {
        guard !busy, !input.isEmpty else { return nil }
        invalidate()
        guard current else { issue = MarkdownPolicy.composition.message; return nil }
        let id = UUID()
        request = id
        let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self, source, target, input] in
            do {
                try Task.checkCancellation()
                let document = try TaskPaperDocument(input, format: source)
                let text = try document.render(target)
                try Task.checkCancellation()
                let result = Preview(id: id, output: text, rows: document.rows.count, warnings: document.warnings)
                await self?.finish(id, preview: result, issue: nil)
            } catch {
                await self?.finish(id, preview: nil, issue: (error as? Problem)?.message ?? UI.failed)
            }
        }
        work = task
        return task
    }

    private func finish(_ id: UUID, preview result: Preview?, issue message: String?) {
        guard request == id else { return }
        request = nil
        work = nil
        guard !Task.isCancelled else { return }
        guard current else { issue = MarkdownPolicy.composition.message; return }
        preview = result
        issue = message
        PlanArchivePolicy.log.debug("Local TaskPaper conversion finished, success \(result != nil, privacy: .public)")
    }

    func copy(using write: (String) -> Bool) {
        guard !busy, let preview else { return }
        guard current else { invalidate(); issue = MarkdownPolicy.composition.message; return }
        let success = write(preview.output)
        // AppKit can deliver editor or sheet events during a pasteboard write.
        guard self.preview?.id == preview.id else { return }
        guard current else { invalidate(); issue = MarkdownPolicy.composition.message; return }
        copied = success
        issue = copied ? nil : UI.copyFailed
    }
}

struct TaskPaperSheet: View {
    enum UI {
        static let title = "Markdown 与 TaskPaper 互转…"
        static let heading = "任务文本转换"
        static let icon = "arrow.left.arrow.right"
        static let input = "输入格式", original = "粘贴或输入原文", output = "转换结果"
        static let privacy = "仅在本机转换临时文本。关闭后不保存，不会更改 OmniFocus 或知识库。"
        static let waiting = "转换后在这里核对结果"
        static let running = "正在转换…"
        static let limit = "未插入文本。请检查选区，输入不能超过 \(TaskPaperDocument.inputLimit) 个 UTF-8 字节。"
        static let failed = "转换失败，请检查来源格式与缩进。"
        static let copyFailed = "未能复制结果，请重试。"
        static let convert = "转换", copy = "复制结果", copied = "已复制", close = "关闭"
        static let copyKey: KeyEquivalent = "c"
        static let width = Desktop.sheetWidth, compactWidth: CGFloat = 440
        static let height = PlannerLayout.editorHeight
        static let noticeHeight: CGFloat = 64
        static let radius: CGFloat = 7
        static func summary(_ preview: TaskPaperSession.Preview) -> String {
            "已转换 \(preview.rows) 行 · \(preview.warnings.count) 条提示"
        }
    }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: TaskPaperSession

    init() { _session = StateObject(wrappedValue: TaskPaperSession()) }
    init(session: TaskPaperSession) { _session = StateObject(wrappedValue: session) }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Label(UI.heading, systemImage: UI.icon).font(.title3.bold())
                Spacer()
                Picker(UI.input, selection: Binding(get: { session.source }, set: { session.select($0) })) {
                    ForEach(TaskPaperDocument.Format.allCases, id: \.self) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).fixedSize()
            }
            Text(UI.privacy).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(UI.original).font(.headline)
            TaskPaperBuffer(session: session, text: "")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background, in: RoundedRectangle(cornerRadius: UI.radius))
            HStack {
                Text("\(session.target.label) \(UI.output)").font(.headline)
                Spacer()
                if let preview = session.preview {
                    Text(UI.summary(preview)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            ZStack {
                if let preview = session.preview {
                    TaskPaperBuffer(session: nil, text: preview.output).id(preview.id)
                } else if session.busy {
                    ProgressView(UI.running).controlSize(.small)
                } else {
                    Text(UI.waiting).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: UI.radius))
            if let warnings = session.preview?.warnings, !warnings.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                        ForEach(warnings.indices, id: \.self) { index in
                            Text(verbatim: warnings[index]).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: UI.noticeHeight)
            }
            if let issue = session.issue { Text(verbatim: issue).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button(UI.close) { session.invalidate(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(session.copied ? UI.copied : UI.copy) {
                    session.copy { text in
                        let board = NSPasteboard.general
                        board.clearContents()
                        return board.setString(text, forType: .string)
                    }
                }
                .keyboardShortcut(UI.copyKey, modifiers: [.shift, .command])
                .disabled(session.preview == nil)
                Button(UI.convert) { session.convert() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.busy || session.input.isEmpty)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: UI.compactWidth, idealWidth: UI.width, maxWidth: UI.width)
        .frame(height: UI.height)
        .onDisappear { session.invalidate() }
    }
}

/// The input owns its undo stack. Neither pane interprets rich content,
/// substitutions or links, even if the source arrived by pasting.
private struct TaskPaperBuffer: NSViewRepresentable {
    let session: TaskPaperSession?
    let text: String

    private final class Editor: NSTextView {
        private let history = UndoManager()
        override var undoManager: UndoManager? { history }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = Editor(frame: .zero)
        view.isRichText = false
        view.importsGraphics = false
        view.isEditable = session != nil
        view.isSelectable = true
        view.allowsUndo = session != nil
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: MistLayout.gap, height: MistLayout.gap)
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .labelColor
        view.layoutManager?.allowsNonContiguousLayout = true
        view.setAccessibilityLabel(session == nil ? TaskPaperSheet.UI.output : TaskPaperSheet.UI.original)
        if let session { session.attach(view) } else { view.string = text }
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? NSTextView)?.delegate = nil
    }
}
