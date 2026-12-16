import AppKit
import SwiftUI
import IsleCore

private enum EntryUI {
    static let title = "任务名称", placeholder = "未命名的任务", note = "添加本机备注"
    static let narrowTitle = "新任务", narrowNote = "本机备注"
    static let indent = "缩进为子任务  Tab", outdent = "上移一级  ⇧Tab", close = "取消本行  Esc"
    static let moveLeft = "decrease.indent", moveRight = "increase.indent", cancel = "xmark"
    static let circle = "circle", tag = "tag", plan = "calendar", due = "calendar.badge.clock"
    static let planned = "计划", deadline = "截止", clear = "清除", apply = "确定"
    static let save = "保存到本机", write = "写入 OmniFocus", narrowWrite = "写入\nOmniFocus"
    static let enter = "↵ ", hint = "回车继续同级，⌘回车完成"
    static let none = "未设置", stale = "标签已失效"
    static let gap: CGFloat = 5, inset: CGFloat = 9, hit: CGFloat = 21, corner: CGFloat = 10
    static let fieldHeight: CGFloat = 19, smallFont: CGFloat = 11, titleFont: CGFloat = 13
    static let outline = 0.52, tint = 0.38, scale = 0.78
    static let narrowLines = 2, one = 1
    static let lineBreaks: Set<String> = ["\r", "\u{3}"]
    static let tagSeparator = "、"
    static func summary(_ first: String, count: Int) -> String {
        count > one ? "\(first) +\(count - one)" : first
    }
}

/// Only interpret commands that the active field editor has passed on after
/// input-method handling. A repeated keystroke never dispatches a second write.
enum InlineTaskKey: Equatable {
    case next, finish, indent, outdent, cancel, consume

    static func action(_ selector: Selector, modifiers: NSEvent.ModifierFlags,
                       composing: Bool, repeated: Bool) -> Self? {
        guard !composing else { return nil }
        let flags = modifiers.intersection(TabPolicy.keys)
        let key: Self
        switch selector {
        case #selector(NSResponder.insertNewline(_:)) where flags.isEmpty: key = .next
        case #selector(NSResponder.insertNewline(_:)) where flags == .command: key = .finish
        case #selector(NSResponder.insertTab(_:)) where flags.isEmpty: key = .indent
        case #selector(NSResponder.insertTab(_:)) where flags == .shift,
             #selector(NSResponder.insertBacktab(_:)) where flags.isEmpty || flags == .shift: key = .outdent
        case #selector(NSResponder.cancelOperation(_:)) where flags.isEmpty: key = .cancel
        default: return nil
        }
        return repeated ? .consume : key
    }
}

private struct InlineTaskInput: NSViewRepresentable {
    private typealias UI = EntryUI
    @Environment(\.paperStyle) private var style
    @Environment(\.isEnabled) private var enabled
    @Binding var text: String
    let focus: UUID?
    let compact: Bool
    let command: (InlineTaskKey) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> EntryField {
        let field = EntryField()
        field.delegate = context.coordinator
        field.setAccessibilityLabel(focus == nil ? UI.note : UI.title)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: EntryField, context: Context) {
        context.coordinator.input = self
        field.placeholderString = focus == nil ? (compact ? UI.narrowNote : UI.note)
                                               : (compact ? UI.narrowTitle : UI.placeholder)
        field.font = .systemFont(ofSize: focus == nil || compact ? UI.smallFont : UI.titleFont,
                                 weight: focus == nil ? .regular : .medium)
        field.textColor = Ink.native(Ink.primary, style: style)
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, (editor?.string ?? field.stringValue) != text {
            field.stringValue = text
        }
        let refocus = enabled && (field.focus != focus || !field.isEnabled)
        field.isEnabled = enabled
        field.focus = focus
        if refocus { field.requestFocus() }
    }

    final class EntryField: NSTextField {
        var focus: UUID?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocus()
        }

        func requestFocus() {
            guard let focus, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEnabled, self.focus == focus,
                      let window = self.window, self.currentEditor() == nil else { return }
                window.makeFirstResponder(self)
                if let editor = self.currentEditor() {
                    editor.selectedRange = NSRange(location: editor.string.utf16.count, length: .zero)
                }
            }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.modifierFlags.intersection(TabPolicy.keys) == .command,
                  let characters = event.charactersIgnoringModifiers, UI.lineBreaks.contains(characters),
                  let editor = currentEditor() as? NSTextView, window?.firstResponder === editor,
                  !editor.hasMarkedText(), let coordinator = delegate as? Coordinator else {
                return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat && isEnabled { coordinator.input.command(.finish) }
            return true
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: InlineTaskInput
        init(_ input: InlineTaskInput) { self.input = input }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? EntryField, field.isEnabled else { return }
            input.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let event = NSApp.currentEvent
            guard let key = InlineTaskKey.action(selector, modifiers: event?.modifierFlags ?? [],
                                               composing: textView.hasMarkedText(),
                                               repeated: event?.type == .keyDown && event?.isARepeat == true)
            else { return false }
            if control.isEnabled { input.command(key) }
            return true
        }
    }
}

/// A draft is owned by the list, so recycling this row never writes or clears
/// a task. Only the currently focused field responds to the creation keys.
struct InlineTaskField: View {
    private typealias UI = EntryUI

    let token: UUID
    @Binding var title: String
    @Binding var note: String
    @Binding var planned: Date?
    @Binding var due: Date?
    @Binding var tagIDs: [String]
    let tags: [PlanFacet]
    let origin: PlanOrigin
    let context: String
    let canIndent: Bool
    let canOutdent: Bool
    let busy: Bool
    let issue: String?
    let submit: (_ continueNext: Bool) -> Void
    let indent: () -> Void
    let outdent: () -> Void
    let cancel: () -> Void
    var compact = false
    var destination: AnyView? = nil

    @UIState private var focus = UUID()
    @UIState private var choosingTags = false

    private var external: Bool { origin == .omniFocus }
    private var action: String { external ? UI.write : UI.save }
    private var entryError: String? {
        do {
            try PlanPolicy.checkInput(title, UI.title, limit: PlanPolicy.maxTitle)
            if !external { try PlanPolicy.checkInput(note, UI.note, limit: PlanPolicy.maxNote) }
            return nil
        } catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack(spacing: UI.gap) {
                Image(systemName: UI.circle).foregroundStyle(Ink.secondary)
                    .frame(width: PlanCalendarLayout.statusSize).accessibilityHidden(true)
                InlineTaskInput(text: $title, focus: focus, compact: compact, command: perform)
                    .frame(maxWidth: .infinity, minHeight: UI.fieldHeight)
                    .help(action + PlanCalendarLayout.separator + UI.hint)
                if !compact { controls; commit }
            }
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                if let destination { destination }
                else if compact { location }
                HStack(spacing: compact ? .zero : MistLayout.interval) {
                    if !compact, destination == nil { location }
                    tagPicker
                    date($planned, label: UI.planned, icon: UI.plan, time: external)
                    date($due, label: UI.deadline, icon: UI.due, time: true)
                }
                if !external {
                    InlineTaskInput(text: $note, focus: nil, compact: compact, command: perform)
                        .frame(maxWidth: .infinity, minHeight: UI.fieldHeight)
                }
            }
            .font(.caption).foregroundStyle(Ink.secondary)
            .padding(.leading, compact ? .zero : UI.gap + PlanCalendarLayout.statusSize)
            if let message = entryError ?? issue {
                Text(verbatim: message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if compact { HStack(spacing: .zero) { controls }; commit }
        }
        .disabled(busy)
        .padding(compact ? MistLayout.verticalInset : UI.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.selected.opacity(UI.tint), in: RoundedRectangle(cornerRadius: UI.corner))
        .overlay { RoundedRectangle(cornerRadius: UI.corner).strokeBorder(Ink.accent.opacity(UI.outline)) }
        .onChange(of: token) { focus = UUID() }
    }

    private func perform(_ key: InlineTaskKey) {
        guard !busy else { return }
        switch key {
        case .next, .finish:
            guard entryError == nil else { return }
            submit(key == .next)
        case .indent: if canIndent { indent() }
        case .outdent: if canOutdent { outdent() }
        case .cancel: cancel()
        case .consume: break
        }
    }

    @ViewBuilder private var controls: some View {
        control(UI.moveLeft, UI.outdent, allowed: canOutdent, key: .outdent)
        control(UI.moveRight, UI.indent, allowed: canIndent, key: .indent)
        control(UI.cancel, UI.close, allowed: true, key: .cancel)
    }

    private func control(_ image: String, _ label: String, allowed: Bool, key: InlineTaskKey) -> some View {
        Button {
            perform(key)
            if key != .cancel { focus = UUID() }
        } label: {
            Image(systemName: image).font(.callout)
                .frame(width: UI.hit, height: UI.hit).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Ink.secondary).disabled(!allowed)
        .help(label).accessibilityLabel(label)
    }

    private var commit: some View {
        let blocked = entryError != nil || title.clean.isEmpty
        return Button { perform(.next) } label: {
            if busy { ProgressView().controlSize(.small) }
            else {
                Text(UI.enter + (external && compact ? UI.narrowWrite : action))
                    .lineLimit(compact ? UI.narrowLines : UI.one)
                    .font(.caption.weight(.semibold)).minimumScaleFactor(UI.scale)
                    .padding(.horizontal, compact ? .zero : UI.gap)
                    .frame(maxWidth: compact ? .infinity : nil, minHeight: UI.hit)
                    .background(Ink.selected, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
        .buttonStyle(.plain).foregroundStyle(Ink.accent).disabled(blocked)
        .help(action + PlanCalendarLayout.separator + UI.hint).accessibilityLabel(action)
    }

    private var location: some View {
        Text(verbatim: context).lineLimit(UI.one).truncationMode(.head).help(context)
    }

    @ViewBuilder private var tagPicker: some View {
        if !tags.isEmpty || !tagIDs.isEmpty {
            let ids = Set(tagIDs)
            let names = ids.isEmpty ? [] : tags.compactMap { ids.contains($0.id) ? $0.fullName : nil }
            let current = names.count == tagIDs.count
            let value = current ? names.first.map { UI.summary($0, count: names.count) } : UI.stale
            Button { choosingTags = true } label: { chip(UI.tag, PlanGroup.tag.label, value) }
                .buttonStyle(.plain)
                .help(current && !names.isEmpty ? names.joined(separator: UI.tagSeparator) : value ?? PlanGroup.tag.label)
                .accessibilityLabel(PlanGroup.tag.label).accessibilityValue(value ?? UI.none)
                .popover(isPresented: $choosingTags) {
                    OmniFacetPopover(options: tags, selected: $tagIDs, single: false, limit: PlanPolicy.maxTags,
                                     close: { choosingTags = false })
                }
                .onChange(of: choosingTags) { if !choosingTags { focus = UUID() } }
        }
    }

    private func chip(_ icon: String, _ label: String, _ value: String?) -> some View {
        HStack(spacing: MistLayout.verticalInset) {
            Image(systemName: icon)
            if !compact { Text(verbatim: value ?? label).lineLimit(UI.one).truncationMode(.middle) }
        }
        .padding(.horizontal, compact ? .zero : UI.gap)
        .frame(minWidth: UI.hit, minHeight: UI.hit)
        .foregroundStyle(value == nil ? Ink.secondary : Ink.accent)
        .background(value == nil ? Color.clear : Ink.selected, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .contentShape(Rectangle())
    }

    private func date(_ value: Binding<Date?>, label: String, icon: String, time: Bool) -> some View {
        let summary = value.wrappedValue.map { $0.formatted(time ? TaskPanelLayout.date : Desktop.dateFormat) }
        return InlineTaskDate(value: value, label: label, time: time, refocus: { focus = UUID() }) {
            chip(icon, label, summary)
        }
        .help(label + PlanCalendarLayout.separator + (summary ?? UI.none))
        .accessibilityLabel(label).accessibilityValue(summary ?? UI.none)
    }
}

private struct InlineTaskDate<Content: View>: View {
    private typealias UI = EntryUI
    @Binding var value: Date?
    let label: String
    let time: Bool
    let refocus: () -> Void
    @ViewBuilder let content: () -> Content
    @UIState private var choosing = false
    @UIState private var draft = Date.now

    var body: some View {
        Button {
            draft = value ?? .now
            choosing = true
        } label: { content() }
        .buttonStyle(.plain)
        .popover(isPresented: $choosing) {
            VStack(spacing: MistLayout.interval) {
                DatePicker(label, selection: $draft, in: PlanPolicy.earliest...PlanPolicy.latest,
                           displayedComponents: time ? [.date, .hourAndMinute] : [.date])
                HStack {
                    Button(UI.clear) { value = nil; choosing = false }.disabled(value == nil)
                    Spacer()
                    Button(UI.apply) {
                        value = time ? draft : PlanPolicy.calendar.startOfDay(for: draft)
                        choosing = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }.fixedSize().padding(PlannerLayout.margin)
        }
        .onChange(of: choosing) { if !choosing { refocus() } }
    }
}
