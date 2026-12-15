import AppKit
import IsleCore
import OSLog

enum AppleWritingUI {
    static let title = "写作工具…", heading = "Apple 写作工具", available = "可用"
    static let selectionHint = "选中一段文字后打开 Apple 写作工具"
    static let stale = Problem("原文或当前范围已变化。请关闭窗口，重新选取内容。")
    static let invalid = Problem("请选取非空文字，去除无效控制字符后重试。")
    static let interrupted = Problem("请先完成当前输入或结束系统写作工具。")
    static let unavailable = Problem("无法打开系统写作工具。请核对「系统设置 → Apple 智能与 Siri」。")
    static let unchanged = Problem("草稿尚未改动。")
    static let copyError = Problem("未能复制结果。")
    static let symbol = NSImage(systemSymbolName: "apple.writing.tools", accessibilityDescription: nil) != nil
        ? "apple.writing.tools" : "sparkles"
}

enum AppleWritingContext: String, Sendable {
    case reading, markdown, dailySummary, dailyReport, weekly
    case reportDay, reportWeek

    var heading: String {
        switch self {
        case .reading: "阅读选区"
        case .markdown: "Markdown 正文"
        case .dailySummary: "工作总结"
        case .dailyReport: "已完成明细"
        case .weekly: "周复盘"
        case .reportDay: "日报写作"
        case .reportWeek: "周报写作"
        }
    }

    var guidance: String {
        switch self {
        case .reading: "选区已放入临时草稿。可复制结果，原文保持不变。"
        case .markdown: "仅替换所选文字。请核对链接、代码和 Markdown 格式，保存前可撤销。"
        case .dailySummary: "核对修改后再写入工作总结。任务状态和统计保持不变。"
        case .dailyReport: "核对明细，使用系统的摘要或改写功能。写入时将替换原工作总结，统计与任务保持不变。"
        case .weekly: "仅更新当前复盘字段。关闭后仍需保存复盘。"
        case .reportDay, .reportWeek: "可在系统面板中改写或总结。请核对数字和日期，预览写作稿后再导出。原报告保留。"
        }
    }

    var action: String {
        switch self {
        case .reading: "复制结果"
        case .markdown: "替换选区"
        case .dailySummary, .dailyReport: "写入总结"
        case .weekly: "应用修改"
        case .reportDay, .reportWeek: "预览写作稿"
        }
    }

    var limit: Int {
        switch self {
        case .reading, .markdown, .reportDay, .reportWeek: AppleWritingPolicy.maxInput
        case .dailySummary, .dailyReport, .weekly: PlanPolicy.maxNote
        }
    }
}

enum AppleWritingPolicy {
    static let chinese = Locale(identifier: "zh-Hans-CN")
    static let maxInput = 8_000
    static let maxBytes = maxInput * MemoryLayout<Unicode.Scalar>.size
    static let tooLong = Problem("一次最多处理 \(maxInput) 字。请缩小范围后重试。")
    static let tooLarge = Problem("草稿超出文字容量，无法继续插入。")

    static func validateInput(_ text: String) throws {
        guard text.utf8.count <= maxBytes, text.count <= maxInput else { throw tooLong }
        guard !text.clean.isEmpty, text.rangeOfCharacter(from: PlanPolicy.multiline) == nil else {
            throw AppleWritingUI.invalid
        }
    }

    static func validateResult(_ text: String, context: AppleWritingContext) throws {
        try validateInput(text)
        if context.limit < maxInput {
            try PlanPolicy.check(text, context.heading, limit: context.limit, lines: true)
        }
    }

    /// Bound pasted and generated replacements before constructing a draft.
    /// A partially edited draft may be empty, but it may never be applied empty.
    static func permitsEdit(_ range: NSRange, in text: String, replacement: String) -> Bool {
        // Range(_:in:) alone can round a split surrogate down to an empty range.
        guard text.utf8.count <= maxBytes, replacement.utf8.count <= maxBytes,
              (try? MarkdownPolicy.check(range, in: text)) != nil,
              let span = Range(range, in: text) else { return false }
        return text.utf8.count - text[span].utf8.count + replacement.utf8.count <= maxBytes
    }
}

/// The native text storage owns the working copy while the system is editing.
/// No binding ever points at the source document, task list or review field.
@MainActor final class AppleWritingSession: NSObject, ObservableObject, NSTextViewDelegate {
    private(set) weak var editor: NSTextView?
    let original: String
    let inputError: String?
    @Published private(set) var draft: String
    @Published private(set) var busy = false
    @Published var issue: String?

    init(text: String) {
        do {
            try AppleWritingPolicy.validateInput(text)
            inputError = nil
            original = text
        } catch {
            inputError = error.localizedDescription
            original = ""
        }
        draft = original
        super.init()
    }

    func attach(_ view: NSTextView) {
        editor = view
        view.string = draft
        view.delegate = self
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString value: String?) -> Bool {
        guard textView === editor else { return false }
        guard let value else { return true }
        guard AppleWritingPolicy.permitsEdit(range, in: textView.string, replacement: value) else {
            issue = AppleWritingPolicy.tooLarge.message
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView, view === editor else { return }
        draft = view.string
        issue = nil
    }

    func textViewWritingToolsWillBegin(_ textView: NSTextView) {
        if textView === editor { busy = true }
    }

    func textViewWritingToolsDidEnd(_ textView: NSTextView) {
        guard textView === editor else { return }
        draft = textView.string
        busy = false
    }

    private func checkedEditor(isCurrent: () -> Bool) throws -> NSTextView {
        guard inputError == nil, isCurrent(), let editor else { throw AppleWritingUI.stale }
        guard !busy, !editor.hasMarkedText() else { throw AppleWritingUI.interrupted }
        if #available(macOS 15.0, *), editor.isWritingToolsActive { throw AppleWritingUI.interrupted }
        return editor
    }

    func restore() throws {
        let view = try checkedEditor(isCurrent: { true })
        view.string = original
        view.undoManager?.removeAllActions()
        draft = original
        issue = nil
    }

    func present(isCurrent: () -> Bool) throws {
        let view = try checkedEditor(isCurrent: isCurrent)
        try AppleWritingPolicy.validateInput(view.string)
        guard #available(macOS 15.2, *), AppleIntelligenceStatus.writingTools() == .available,
              let window = view.window, window.makeFirstResponder(view), window.firstResponder === view,
              view.writingToolsBehavior != .none else { throw AppleWritingUI.unavailable }
        view.selectAll(nil)
        let action = #selector(NSResponder.showWritingTools(_:))
        guard view.responds(to: action), NSApp.sendAction(action, to: view, from: nil) else {
            throw AppleWritingUI.unavailable
        }
        Desktop.log.info("Writing Tools requested for isolated text")
    }

    func result(context: AppleWritingContext, isCurrent: () -> Bool) throws -> String {
        let view = try checkedEditor(isCurrent: isCurrent)
        let current = view.string
        guard current.utf8.elementsEqual(draft.utf8) else { throw AppleWritingUI.interrupted }
        try AppleWritingPolicy.validateResult(current, context: context)
        guard context == .reading || !current.utf8.elementsEqual(original.utf8) else {
            throw AppleWritingUI.unchanged
        }
        return current
    }
}
