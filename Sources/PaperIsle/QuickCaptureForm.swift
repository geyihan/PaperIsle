import AppKit
import OSLog
import SwiftUI
import IsleCore

private enum QuickCaptureUI {
    static let kindPickerLabel = "捕获类型", kindNote = "笔记", kindThought = "想法", kindTask = "任务"
    static let pasteTitle = "粘贴纯文本", pasteSymbol = "doc.on.clipboard"
    static let pasteHelp = "将剪贴板纯文本追加到末尾"
    static let titlePreviewLabel = "标题", titlePreviewSymbol = "text.alignleft"
    static let scheduleAppliedLabel = "排期", scheduleSuggestionLabel = "建议排期"
    static let scheduleNotAppliedTag = "保留原文", schedulePreviewSymbol = "calendar.badge.clock"
    static let applySuggestionTitle = "采用排期"
    static let issueSymbol = "exclamationmark.triangle.fill"
    static let destinationPrefix = "保存至"
    static let destinationDraftTitle = "本机草稿箱", destinationDraftSymbol = "tray"
    static let destinationTaskTitle = "本机计划", destinationTaskSymbol = "checklist"
    static let automaticCalendar = " · 定时任务沿用日历自动同步设置"
    static let savingTitle = "正在保存…", hideTitle = "隐藏", saveTitle = "保存", saveShortcutTitle = "⌘↩"
    static let size = CGSize(width: 540, height: 330), title = "快速捕获"
    static let panelPadding: CGFloat = 16, sectionSpacing: CGFloat = 10, headerSpacing: CGFloat = 12
    static let inlineSpacing: CGFloat = 6, tightSpacing: CGFloat = 4, footerButtonSpacing: CGFloat = 8
    static let pickerWidth: CGFloat = 216, editorInset: CGFloat = 4, editorMinHeight: CGFloat = 72
    static let horizontalPadding: CGFloat = 10, previewVerticalPadding: CGFloat = 8, issueVerticalPadding: CGFloat = 6
    static let cardCornerRadius: CGFloat = 10, smallCornerRadius: CGFloat = 8, hairline: CGFloat = 1
    static let previewLineLimit = 1, issueLineLimit = 2
    static let fullOpacity = 1.0, disabledOpacity = 0.65, shortcutOpacity = 0.85
    static let editorSurfaceOpacity = 0.03, previewTintOpacity = 0.08, previewBorderOpacity = 0.35
    static let issueBackgroundOpacity = 0.08, issueBorderOpacity = 0.25
}

@MainActor
struct QuickCaptureForm: View {
    private typealias UI = QuickCaptureUI
    @ObservedObject var model: Workspace
    @ObservedObject var draft: QuickCaptureDraft
    let close: () -> Void
    static let panelSize = UI.size
    static let title = UI.title

    var body: some View {
        VStack(alignment: .leading, spacing: UI.sectionSpacing) {
            headerBar
            editorSurface
            if let title = draft.titlePreview, let schedule = draft.schedulePreview {
                schedulePreviewCard(title: draft.applySuggestion ? title : draft.text, schedule: schedule)
            }
            if let issue = draft.issue {
                issueBanner(issue)
            }
            Divider()
            footerBar
        }
        .padding(UI.panelPadding)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .background(Ink.sheet)
        .preferredColorScheme(model.appearance.tone.scheme)
        .paperTint()
        .environment(\.paperStyle, model.appearance.style)
    }

    private var headerBar: some View {
        HStack(spacing: UI.headerSpacing) {
            Picker(UI.kindPickerLabel, selection: $draft.kind) {
                Text(UI.kindNote).tag(QuickCaptureStore.Kind.note)
                Text(UI.kindThought).tag(QuickCaptureStore.Kind.thought)
                Text(UI.kindTask).tag(QuickCaptureStore.Kind.task)
            }.pickerStyle(.segmented).labelsHidden().frame(width: UI.pickerWidth)
            Spacer()
            Button(UI.pasteTitle, systemImage: UI.pasteSymbol) { draft.importText() }
                .controlSize(.small).help(UI.pasteHelp)
        }.disabled(draft.busy)
    }

    private var editorSurface: some View {
        let shape = RoundedRectangle(cornerRadius: UI.cardCornerRadius, style: .continuous)
        return QuickCaptureEditor(draft: draft)
            .padding(UI.editorInset)
            .frame(maxWidth: .infinity, minHeight: UI.editorMinHeight, maxHeight: .infinity, alignment: .topLeading)
            .disabled(draft.busy)
            .opacity(draft.busy ? UI.disabledOpacity : UI.fullOpacity)
            .background(shape.fill(Color.primary.opacity(UI.editorSurfaceOpacity)))
            .overlay(shape.strokeBorder(Ink.edge, lineWidth: UI.hairline))
            .clipShape(shape)
    }

    private func schedulePreviewCard(title: String, schedule: String) -> some View {
        let applied = draft.applySuggestion
        let shape = RoundedRectangle(cornerRadius: UI.smallCornerRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: UI.tightSpacing) {
            HStack(spacing: UI.inlineSpacing) {
                Label(UI.titlePreviewLabel, systemImage: UI.titlePreviewSymbol)
                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                Text(verbatim: title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(applied ? Ink.primary : Ink.secondary)
                    .lineLimit(UI.previewLineLimit)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(Text(verbatim: title))
                Toggle(UI.applySuggestionTitle, isOn: $draft.applySuggestion)
                    .toggleStyle(.checkbox).controlSize(.small).fixedSize().disabled(draft.busy)
            }

            HStack(spacing: UI.inlineSpacing) {
                Label(applied ? UI.scheduleAppliedLabel : UI.scheduleSuggestionLabel,
                      systemImage: UI.schedulePreviewSymbol).font(.caption).fixedSize()
                Text(verbatim: schedule)
                    .font(.caption.weight(.medium))
                    .lineLimit(UI.previewLineLimit)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(Text(verbatim: schedule))
                if !applied {
                    Text(verbatim: UI.scheduleNotAppliedTag)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }.foregroundStyle(applied ? Ink.accent : Ink.secondary)
        }
        .padding(.horizontal, UI.horizontalPadding)
        .padding(.vertical, UI.previewVerticalPadding)
        .fixedSize(horizontal: false, vertical: true)
        .background(shape.fill(applied ? Ink.accent.opacity(UI.previewTintOpacity) : Ink.paper))
        .overlay(shape.strokeBorder(applied ? Ink.accent.opacity(UI.previewBorderOpacity) : Ink.edge,
                                    lineWidth: UI.hairline))
    }

    private func issueBanner(_ issue: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: UI.smallCornerRadius, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: UI.inlineSpacing) {
            Image(systemName: UI.issueSymbol)
                .font(.caption)
                .foregroundStyle(Color.red)
            Text(verbatim: issue)
                .font(.caption)
                .foregroundStyle(Color.red)
                .lineLimit(UI.issueLineLimit)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(Text(verbatim: issue))
        }
        .padding(.horizontal, UI.horizontalPadding)
        .padding(.vertical, UI.issueVerticalPadding)
        .fixedSize(horizontal: false, vertical: true)
        .background(shape.fill(Color.red.opacity(UI.issueBackgroundOpacity)))
        .overlay(shape.strokeBorder(Color.red.opacity(UI.issueBorderOpacity), lineWidth: UI.hairline))
        .accessibilityElement(children: .combine)
    }

    private var footerBar: some View {
        HStack(spacing: UI.footerButtonSpacing) {
            Group {
                if draft.kind == .task {
                    TaskDestination(sync: model.calendarSync)
                } else {
                    Label(UI.destinationPrefix + UI.destinationDraftTitle, systemImage: UI.destinationDraftSymbol)
                }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize()
            Spacer()
            if draft.busy {
                ProgressView().controlSize(.small).accessibilityLabel(UI.savingTitle)
            }
            Button(UI.hideTitle) { draft.hide(close) }.disabled(draft.busy)
            Button {
                draft.submit(in: model, onSaved: close)
            } label: {
                HStack(spacing: UI.tightSpacing) {
                    Text(verbatim: UI.saveTitle)
                    Text(verbatim: UI.saveShortcutTitle)
                        .font(.caption)
                        .opacity(UI.shortcutOpacity)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Ink.accent)
            .controlSize(.regular)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!draft.canSave)
            .accessibilityLabel(Text(verbatim: UI.saveTitle))
        }
    }

    static func taskDestination(for settings: CalendarSyncConfig) -> String {
        let title = UI.destinationPrefix + UI.destinationTaskTitle
        guard settings.enabled, settings.automatic, settings.origins.contains(.local),
              settings.defaultCalendarID != nil else { return title }
        return title + UI.automaticCalendar
    }

    private struct TaskDestination: View {
        @ObservedObject var sync: CalendarSyncController
        var body: some View {
            Label(QuickCaptureForm.taskDestination(for: sync.config), systemImage: UI.destinationTaskSymbol)
        }
    }
}

private enum CaptureInputPolicy {
    static let note = "写下笔记，稍后在草稿箱中整理"
    static let thought = "记下此刻的想法"
    static let task = "例如，明天下午三点整理项目资料 30分钟"
    static let noText = "剪贴板没有可用的纯文本。"
    static let privateClipboard = Problem("剪贴板内容带有隐私标记，未粘贴。")
    static let changedClipboard = Problem("读取期间剪贴板已变化，未粘贴。")
    static let changed = "输入已变化，保留当前内容。"
    static let changedAfterSave = "原内容已保存，新输入仍保留在这里。"
    static let failed = "保存失败，内容已保留。"
    static let zoneChanged = "时区已变化，请核对更新后的排期再保存。"
    static let line = "\n", space = " "
    static let placeholderInset: CGFloat = 5
    static let historyChanges: [Notification.Name] = [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange]
    static let separator = " · ", estimate = "预计 "

    static func summary(_ parsed: NaturalDateMatch, at reference: Date, zone: TimeZone) -> String {
        var parts = [String]()
        if parsed.plannedDay != nil || parsed.plannedClock != nil {
            var calendar = PlanPolicy.calendar
            calendar.timeZone = zone
            parts.append(WeekPolicy.key(parsed.plannedDay ?? reference, calendar: calendar))
        }
        if let clock = parsed.plannedClock { parts.append(clock.label) }
        if let minutes = parsed.estimatedMinutes { parts.append(estimate + PlanTimeModel.formatMinutes(minutes)) }
        return parts.joined(separator: separator)
    }
}

/// The panel may be destroyed and recreated. Keep one local buffer outside
/// the view and only clear the exact bytes acknowledged by the writer.
@MainActor
final class QuickCaptureDraft: NSObject, ObservableObject, NSTextViewDelegate {
    private typealias UI = CaptureInputPolicy
    typealias Kind = QuickCaptureStore.Kind
    struct Submission {
        let text: String
        let kind: Kind
        let applySuggestion: Bool
        let reference: Date
        let zone: TimeZone
        let preview: NaturalDateMatch?
    }

    @Published private(set) var busy = false
    @Published private(set) var issue: String?
    @Published private var composing = false
    @Published var kind = Kind.note {
        didSet { if kind != oldValue { refresh() } }
    }
    @Published var applySuggestion = true {
        didSet {
            if !updatingApplySuggestion && suggestion?.requiresConfirmation != true {
                preferredApplySuggestion = applySuggestion
            }
        }
    }
    @Published var text = String() {
        didSet {
            guard !oldValue.utf8.elementsEqual(text.utf8) else { return }
            if let editor, !editor.composing, !editor.string.utf8.elementsEqual(text.utf8) {
                editor.string = text
                editor.undoManager?.removeAllActions()
                editor.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
            }
            refresh()
        }
    }

    private var reference = Date.now
    private var zone = TimeZone.current
    private var suggestion: NaturalDateMatch?
    private var valid = false
    private var preferredApplySuggestion = true
    private var updatingApplySuggestion = false
    private weak var editor: FocusJotTextView?

    var hasInput: Bool { !text.isEmpty || editor?.composing == true || editor?.string.isEmpty == false }

    /// Quit can run a modal confirmation and then suspend while other editors
    /// save. Consent to discard covers only the input present at that point.
    func exitCheck() -> @MainActor () -> Bool {
        let original = text, mode = kind, live = editor?.string ?? text
        let marked = editor?.composing ?? composing
        return { [self] in
            !busy && mode == kind && marked == (editor?.composing ?? composing) &&
            original.utf8.elementsEqual(text.utf8) &&
            live.utf8.elementsEqual((editor?.string ?? text).utf8)
        }
    }

    var isEmpty: Bool { text.isEmpty && !composing }
    var canSave: Bool { valid && !busy && !composing }
    var titlePreview: String? { suggestion?.cleanedTitle }
    var schedulePreview: String? {
        suggestion.map { UI.summary($0, at: reference, zone: zone) }
    }
    var placeholder: String {
        switch kind {
        case .note: UI.note
        case .thought: UI.thought
        case .task: UI.task
        }
    }

    private func setApplySuggestion(_ value: Bool) {
        guard applySuggestion != value else { return }
        updatingApplySuggestion = true
        applySuggestion = value
        updatingApplySuggestion = false
    }

    private func refresh() {
        valid = false
        reference = .now
        zone = .current
        issue = nil
        suggestion = nil
        guard !text.isEmpty else {
            setApplySuggestion(preferredApplySuggestion)
            return
        }
        do {
            try QuickCaptureStore.validate(text, as: kind)
            if kind == .task, let parsed = QuickCaptureStore.suggestion(text, at: reference),
               parsed.hasStructuredFields, !parsed.cleanedTitle.clean.isEmpty {
                suggestion = parsed
            }
            valid = true
        } catch { issue = (error as? Problem)?.message ?? UI.failed }
        if suggestion?.requiresConfirmation == true {
            setApplySuggestion(false)
        } else if suggestion != nil {
            setApplySuggestion(preferredApplySuggestion)
        }
    }

    private func settled() -> Bool {
        guard !busy else { return false }
        guard let editor else { return true }
        guard !editor.composing else { issue = MarkdownPolicy.composition.message; return false }
        guard editor.string.utf8.elementsEqual(text.utf8) else { issue = UI.changed; return false }
        return true
    }

    func hide(_ close: () -> Void) {
        guard settled() else { return }
        close()
    }

    func importText() {
        importText(from: .general)
    }

    /// Check every item, including those after a public plain-text item.
    /// A lazy provider may replace the board or add a type while serving text.
    func importText(from board: NSPasteboard,
                    read: @MainActor (NSPasteboard) -> String? = { $0.string(forType: .string) }) {
        importText {
            let revision = board.changeCount
            @MainActor func verify() throws {
                let marker = MCPPrivateClipboard.concealedType
                guard let types = board.types else { throw Problem(UI.noText) }
                guard !types.contains(marker) else { throw UI.privateClipboard }
                guard let items = board.pasteboardItems, !items.isEmpty else { throw Problem(UI.noText) }
                guard !items.contains(where: { $0.types.contains(marker) }) else {
                    throw UI.privateClipboard
                }
                guard revision == board.changeCount else { throw UI.changedClipboard }
            }
            try verify()
            let value = read(board)
            try verify()
            return value
        }
    }

    /// A pasteboard provider can reenter AppKit. Never replace an edit made
    /// while waiting, or read the board during rendering or panel activation.
    func importText(using read: () throws -> String?) {
        guard settled() else { return }
        let before = text, mode = kind, source = editor
        func unchanged() -> Bool {
            settled() && editor === source && kind == mode && text.utf8.elementsEqual(before.utf8)
        }
        do {
            let result = try read()
            guard unchanged() else { issue = UI.changed; return }
            guard let value = result, !value.isEmpty else { issue = UI.noText; return }
            try MarkdownPolicy.validate(value)
            guard !value.clean.isEmpty else { issue = UI.noText; return }
            let separator = text.isEmpty ? String() : (kind == .task ? UI.space : UI.line)
            let addition = separator + value
            let next = text + addition
            try QuickCaptureStore.validate(next, as: kind)
            if let editor {
                editor.window?.makeFirstResponder(editor)
                guard unchanged() else { issue = UI.changed; return }
                // A paste is a separate edit, even immediately after typing.
                editor.breakUndoCoalescing()
                editor.insertText(addition, replacementRange: NSRange(location: before.utf16.count, length: .zero))
                editor.breakUndoCoalescing()
            } else {
                text = next
            }
        } catch { issue = (error as? Problem)?.message ?? UI.failed }
    }

    func submit(in model: Workspace, onSaved: @escaping () -> Void) {
        submit(using: { input in
            _ = try await QuickCaptureStore.save(input.text, as: input.kind, in: model,
                                                  applySuggestion: input.applySuggestion, at: input.reference)
        }, onSaved: onSaved)
    }

    @discardableResult
    func submit(using save: @escaping @MainActor (Submission) async throws -> Void,
                onSaved: @escaping () -> Void) -> Task<Void, Never>? {
        guard settled(), canSave else { return nil }
        if suggestion != nil, applySuggestion, zone != .current {
            refresh()
            issue = UI.zoneChanged
            return nil
        }
        let input = Submission(text: text, kind: kind, applySuggestion: applySuggestion && suggestion != nil,
                               reference: reference, zone: zone, preview: suggestion)
        busy = true
        issue = nil
        return Task { @MainActor in
            do {
                try Task.checkCancellation()
                guard input.kind == kind, text.utf8.elementsEqual(input.text.utf8) else { throw PlanArchivePolicy.stale }
                // The queued action may start after a clock or time-zone change.
                if input.applySuggestion, input.zone != .current ||
                    QuickCaptureStore.suggestion(input.text, at: input.reference) != input.preview {
                    busy = false
                    refresh()
                    issue = UI.zoneChanged
                    return
                }
                try await save(input)
                busy = false
                guard kind == input.kind, text.utf8.elementsEqual(input.text.utf8), settled() else {
                    issue = UI.changedAfterSave
                    return
                }
                text = String()
                onSaved()
            } catch {
                busy = false
                issue = (error as? Problem)?.message ?? UI.failed
                PlanArchivePolicy.log.notice("Quick capture save interrupted, input retained")
            }
        }
    }

    func attach(_ view: FocusJotTextView) {
        for name in UI.historyChanges {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let history = view.undoManager {
                NotificationCenter.default.addObserver(self, selector: #selector(historyChanged(_:)),
                                                       name: name, object: history)
            }
        }
        editor = view
        view.string = text
        view.delegate = self
        view.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
        view.finishComposition = { [weak self, weak view] in
            guard let self, let view, view === self.editor else { return }
            self.accept(view)
        }
    }

    // AppKit may update the text storage before delivering textDidChange
    // during undo. A close or submit in that gap must use the visible text.
    @objc private func historyChanged(_ notification: Notification) {
        guard let editor, editor.delegate === self, let history = notification.object as? UndoManager,
              editor.undoManager === history, !editor.composing,
              !editor.string.utf8.elementsEqual(text.utf8) else { return }
        accept(editor)
    }

    func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString value: String?) -> Bool {
        guard !busy, let editor, view === editor, view.isEditable else { return false }
        guard let value, !editor.composing else { return true }
        do {
            guard let storage = view.textStorage else { throw MarkdownPolicy.stale }
            try MarkdownPolicy.preflight(storage.mutableString, range: range, replacement: value)
            return true
        } catch {
            issue = MarkdownPolicy.limit.message
            return false
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let editor, notification.object as? NSTextView === editor else { return }
        accept(editor)
    }

    private func accept(_ view: FocusJotTextView) {
        if composing != view.composing { composing = view.composing }
        guard !composing else { return }
        do {
            try MarkdownPolicy.validate(view.string)
            text = view.string
        } catch {
            view.string = text
            view.undoManager?.removeAllActions()
            issue = MarkdownPolicy.limit.message
        }
    }
}

private struct QuickCaptureEditor: View {
    @ObservedObject var draft: QuickCaptureDraft
    var body: some View {
        Buffer(draft: draft)
            .overlay(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(verbatim: draft.placeholder)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, MistLayout.gap + CaptureInputPolicy.placeholderInset)
                        .padding(.vertical, MistLayout.gap)
                        .allowsHitTesting(false)
                }
            }
    }

    private struct Buffer: NSViewRepresentable {
        let draft: QuickCaptureDraft

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            // Reuse the existing marked-text handling and per-editor undo stack.
            let view = FocusJotTextView(frame: .zero)
            view.isRichText = false
            view.importsGraphics = false
            view.isSelectable = true
            view.allowsUndo = true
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
            view.font = .systemFont(ofSize: NSFont.systemFontSize)
            view.textColor = .labelColor
            draft.attach(view)
            scroll.documentView = view
            DispatchQueue.main.async { [weak view] in
                guard let view, let window = view.window, view.isEditable else { return }
                window.makeFirstResponder(view)
            }
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let view = scroll.documentView as? FocusJotTextView else { return }
            if view.isEditable == draft.busy { view.isEditable = !draft.busy }
            view.setAccessibilityLabel(draft.placeholder)
        }

        static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
            guard let view = scroll.documentView as? FocusJotTextView else { return }
            view.delegate = nil
            view.finishComposition = nil
        }
    }
}
