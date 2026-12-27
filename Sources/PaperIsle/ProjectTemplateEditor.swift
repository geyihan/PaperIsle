import AppKit
import SwiftUI
import IsleCore

/// Edits the sheet's working copy only. Template expansion and any later
/// persistence are separate actions owned by the containing sheet.
struct ProjectTemplateEditor: View {
    @Binding var pattern: String
    @Binding var customer: String
    @Binding var start: Date
    let onPreview: () -> Void

    enum UI {
        static let customer = "客户名称", start = "开始日期", resetDate = "日期无效，改为今天"
        static let title = "Markdown 模板", preview = "预览资料", restore = "恢复示例…"
        static let restoreTitle = "恢复示例模板？", confirm = "恢复示例"
        static let restoreMessage = "将替换当前窗口中的模板正文。客户、开始日期和原文档保持不变。"
        static let changed = "模板正文已变化，请重新核对。"
        static let invalid = "模板最多 \(Policy.maxNote) 字、\(TaskPaperDocument.inputLimit) 个 UTF-8 字节，不能含非法控制字符。"
        static let nameLimit = "客户名称须为单行，最多 \(Policy.maxName) 字。"
        static let output = "配套资料", body = "资料正文预览"
        static let choose = "请选择资料", unavailable = "资料不可用，请重新预览。"
        static let stale = "所选资料已变化，请重新选择。"
        static let radius: CGFloat = 6

        static func validPattern(_ text: String) -> Bool {
            text.utf8.count <= TaskPaperDocument.inputLimit && (try? MarkdownPolicy.validate(text)) != nil
        }

        static func validName(_ text: String) -> Bool {
            text.utf8.count <= TemplatePolicy.maxNameBytes && text.count <= Policy.maxName &&
                text.rangeOfCharacter(from: PlanPolicy.singleLine) == nil
        }

        static func allows(_ range: NSRange, in original: String, replacement: String) -> Bool {
            guard replacement.utf8.count <= TaskPaperDocument.inputLimit,
                  original.utf8.count <= TaskPaperDocument.inputLimit,
                  (try? MarkdownPolicy.check(range, in: original)) != nil,
                  let span = Range(range, in: original) else { return false }
            return validPattern(original.replacingCharacters(in: span, with: replacement))
        }
    }

    struct Restore: Identifiable {
        let id = UUID()
        let before: String
        func matches(_ text: String) -> Bool { before.utf8.elementsEqual(text.utf8) }
    }

    @UIState private var restore: Restore?
    @UIState private var issue: String?

    init(pattern: Binding<String>, customer: Binding<String>, start: Binding<Date>, onPreview: @escaping () -> Void) {
        _pattern = pattern
        _customer = customer
        _start = start
        self.onPreview = onPreview
    }

    private var editableName: Binding<String> {
        Binding(get: { customer }, set: { value in
            guard UI.validName(value) else { issue = UI.nameLimit; return }
            customer = value
            issue = nil
        })
    }

    private var validDate: Bool { (try? PlanPolicy.validateDate(start)) != nil }
    var ready: Bool {
        validDate && UI.validName(customer) && !customer.clean.isEmpty &&
            UI.validPattern(pattern) && !pattern.clean.isEmpty &&
            issue != UI.invalid && issue != UI.nameLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: PlannerLayout.gap) {
                TextField(UI.customer, text: editableName).autocorrectionDisabled()
                    .accessibilityLabel(UI.customer)
                if validDate {
                    DatePicker(UI.start, selection: $start, in: PlanPolicy.earliest...PlanPolicy.latest,
                               displayedComponents: .date).environment(\.calendar, PlanPolicy.calendar).fixedSize()
                } else {
                    Button(UI.resetDate) { start = PlanPolicy.calendar.startOfDay(for: .now) }
                }
            }
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                Button(UI.restore) { restore = Restore(before: pattern) }
                    .disabled(pattern.utf8.elementsEqual(ProjectTemplate.example.utf8))
            }
            Text(verbatim: ProjectTemplate.variableHint).font(.callout)
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ProjectTemplateBuffer(text: $pattern, issue: $issue, readOnly: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background, in: RoundedRectangle(cornerRadius: UI.radius))
            HStack {
                if let problem = issue ?? (UI.validPattern(pattern) ? nil : UI.invalid) {
                    Text(verbatim: problem).font(.caption).foregroundStyle(.red)
                } else {
                    Text("\(pattern.count) / \(Policy.maxNote) 字")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                Button(UI.preview) {
                    guard ready else { return }
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() {
                        issue = MarkdownPolicy.composition.message
                        return
                    }
                    issue = nil
                    onPreview()
                }.keyboardShortcut(.return, modifiers: .command).disabled(!ready)
            }
        }
        .onChange(of: pattern) { issue = nil }
        .alert(item: $restore) { request in
            Alert(title: Text(UI.restoreTitle), message: Text(UI.restoreMessage),
                  primaryButton: .destructive(Text(UI.confirm)) {
                      guard request.matches(pattern) else { issue = UI.changed; return }
                      pattern = ProjectTemplate.example
                      issue = nil
                  }, secondaryButton: .cancel(Text(PlannerLayout.cancel)))
        }
    }
}

struct ProjectTemplatePreview: View {
    typealias Output = ProjectTemplate.Output
    private typealias UI = ProjectTemplateEditor.UI
    let documents: [Output]
    @Binding var selected: UUID?

    /// Never substitute a similarly named document from a different project.
    var unique: Bool {
        !documents.isEmpty && Set(documents.map(\.id)).count == documents.count
    }
    var current: Output? {
        guard unique, let selected else { return nil }
        return documents.first { $0.id == selected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            if unique {
                Picker(UI.output, selection: Binding(get: { current?.id }, set: { id in
                    guard let id, documents.contains(where: { $0.id == id }) else { return }
                    selected = id
                })) {
                    if current == nil { Text(UI.choose).tag(UUID?.none) }
                    ForEach(documents) { output in
                        Text(verbatim: output.title).tag(Optional(output.id))
                    }
                }.pickerStyle(.menu)
                if let current {
                    Text(verbatim: current.title).font(.headline).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ProjectTemplateBuffer(text: .constant(current.body), issue: .constant(nil), readOnly: true)
                        .id(current.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background, in: RoundedRectangle(cornerRadius: UI.radius))
                } else {
                    Text(selected == nil ? UI.choose : UI.stale).foregroundStyle(.secondary)
                    Spacer(minLength: .zero)
                }
            } else {
                Text(UI.unavailable).foregroundStyle(.secondary)
                Spacer(minLength: .zero)
            }
        }
    }
}

/// Plain text keeps relative dates, dashes and braces intact. A source switch
/// replaces only this editor's buffer and discards its private undo history.
private struct ProjectTemplateBuffer: NSViewRepresentable {
    private typealias UI = ProjectTemplateEditor.UI
    @Binding var text: String
    @Binding var issue: String?
    let readOnly: Bool
    @Environment(\.isEnabled) private var enabled

    private final class Editor: NSTextView {
        private let history = UndoManager()
        override var undoManager: UndoManager? { history }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ProjectTemplateBuffer
        var synchronizedText: String

        init(_ parent: ProjectTemplateBuffer) {
            self.parent = parent
            synchronizedText = parent.text
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange,
                      replacementString value: String?) -> Bool {
            guard parent.enabled, !parent.readOnly else { return false }
            guard let value else { return true }
            guard UI.allows(range, in: textView.string, replacement: value)
            else { parent.issue = UI.invalid; return false }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, !parent.readOnly else { return }
            guard parent.enabled, UI.validPattern(view.string) else {
                view.string = parent.text
                view.undoManager?.removeAllActions()
                parent.issue = UI.invalid
                return
            }
            synchronizedText = view.string
            parent.text = synchronizedText
            parent.issue = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = Editor(frame: .zero)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = !readOnly
        view.isSelectable = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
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
        view.setAccessibilityLabel(readOnly ? UI.body : UI.title)
        view.string = text
        view.isEditable = enabled && !readOnly
        if !readOnly { view.delegate = context.coordinator }
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = enabled && !readOnly
        guard !context.coordinator.synchronizedText.utf8.elementsEqual(text.utf8) else { return }
        context.coordinator.synchronizedText = text
        if view.hasMarkedText() {
            // A new source must not inherit an unfinished composition from
            // the former editor contents.
            view.delegate = nil
            view.unmarkText()
            view.inputContext?.discardMarkedText()
            view.delegate = context.coordinator
        }
        view.string = text
        view.undoManager?.removeAllActions()
        view.scrollToBeginningOfDocument(nil)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? NSTextView)?.delegate = nil
    }
}
