import AppKit
import IsleCore
import OSLog
import SwiftUI

/// Keep source offsets separate from display text. Identical headings and
/// canonically equivalent spellings must never redirect a jump.
struct WritingOutlineIndex: Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: Int
        let level: Int
        let label: String
        let caret: NSRange
    }

    private let source: String
    let entries: [Entry]

    init(_ text: String) throws {
        let parsed = try LiveMarkdown(text)
        let original = text as NSString
        var entries = [Entry]()
        for line in parsed.lines {
            try Task.checkCancellation()
            guard case let .heading(level) = line.block, let prefix = line.prefix else { continue }
            var visible = IndexSet(integersIn: NSMaxRange(prefix)..<NSMaxRange(line.range))
            for span in line.spans {
                try Task.checkCancellation()
                visible.remove(integersIn: span.range.location..<span.content.location)
                visible.remove(integersIn: NSMaxRange(span.content)..<NSMaxRange(span.range))
            }
            var label = "", first: Int?
            for segment in visible.rangeView {
                let part = original.substring(with: NSRange(segment))
                if first == nil, let start = part.firstIndex(where: { !$0.isWhitespace }) {
                    first = segment.lowerBound + part[..<start].utf16.count
                }
                label += part
            }
            // A newly typed "# " has a heading font but no title yet.
            guard let first else { continue }
            entries.append(Entry(id: line.range.location, level: level, label: label.clean,
                                 caret: NSRange(location: first, length: .zero)))
        }
        try Task.checkCancellation()
        self.source = text
        self.entries = entries
    }

    func matches(_ text: String) -> Bool { source.utf8.elementsEqual(text.utf8) }

    /// Selection notifications are frequent, including when the caret is at
    /// the start of a long note. Find the nearest preceding line by offset.
    func section(at offset: Int) -> Entry? {
        guard offset >= .zero, offset <= source.utf16.count else { return nil }
        var lower = entries.startIndex, upper = entries.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / Layout.halves
            if entries[middle].id <= offset { lower = entries.index(after: middle) }
            else { upper = middle }
        }
        return lower == entries.startIndex ? nil : entries[entries.index(before: lower)]
    }

    @MainActor @discardableResult
    func jump(to id: Int, in markdown: MarkdownSession) -> Bool {
        guard let entry = section(at: id), entry.id == id,
              let view = markdown.view, view.delegate === markdown, view.isEditable,
              !markdown.hasPendingInput, markdown.table == nil, markdown.writing == nil,
              matches(view.string), (try? MarkdownPolicy.check(entry.caret, in: view.string)) != nil
        else { return false }
        if let window = view.window, !window.makeFirstResponder(view) { return false }
        guard markdown.view === view, view.delegate === markdown, view.isEditable,
              !markdown.hasPendingInput, markdown.table == nil, markdown.writing == nil, matches(view.string)
        else { return false }
        view.breakUndoCoalescing()
        view.setSelectedRange(entry.caret)
        view.scrollRangeToVisible(entry.caret)
        return true
    }

    private enum Layout {
        static let halves = 2
    }
}

struct WritingOutline: View {
    private enum Layout {
        static let title = "标题大纲", empty = "还没有标题"
        static let hint = "在行首输入 # 和空格，再写下标题。"
        static let failed = "暂时无法读取标题"
        static let indent: CGFloat = 8
        static let lines = 2
        static func level(_ depth: Int) -> String { "H\(depth)" }
        static func accessibility(_ entry: WritingOutlineIndex.Entry) -> String {
            "\(entry.level) 级标题，\(entry.label)"
        }
    }

    private struct Request: Equatable, Sendable {
        let editor: ObjectIdentifier
        let text: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.editor == rhs.editor && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    let text: String
    @ObservedObject var markdown: MarkdownSession
    var didJump: () -> Void = {}
    @UIState private var result: (editor: ObjectIdentifier, index: WritingOutlineIndex)?
    @UIState private var failed: Request?
    @UIState private var selected: Int?

    var body: some View {
        let request = Request(editor: ObjectIdentifier(markdown), text: text)
        let index = result?.editor == request.editor ? result?.index : nil
        let fresh = index?.matches(text) == true
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Text(Layout.title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let index, failed != request {
                    Text(index.entries.count.formatted()).font(.callout.monospacedDigit())
                        .foregroundStyle(Ink.secondary)
                }
            }
            .padding(MistLayout.interval)
            Divider()
            if failed == request {
                message(Layout.failed)
            } else if let index {
                if index.entries.isEmpty {
                    message(Layout.empty, hint: Layout.hint)
                } else {
                    // EditorPane disables inactive tabs. AppKit updates isEditable
                    // later during reconciliation, so read it at click time only.
                    headings(index)
                        .disabled(!fresh || markdown.hasPendingInput || markdown.table != nil || markdown.writing != nil)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(Ink.primary)
        .background(Ink.sidebar)
        .task(id: request) { await load(request) }
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            guard fresh, let index, let view = note.object as? MarkdownTextView, view === markdown.view,
                  !markdown.hasPendingInput, index.matches(view.string) else { return }
            selected = index.section(at: view.selectedRange().location)?.id
        }
    }

    private func message(_ title: String, hint: String? = nil) -> some View {
        VStack(spacing: MistLayout.gap) {
            Text(title).font(.callout.weight(.medium))
            if let hint { Text(hint).font(.caption).foregroundStyle(Ink.secondary) }
        }
        .multilineTextAlignment(.center)
        .padding(MistLayout.interval)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func headings(_ index: WritingOutlineIndex) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                    ForEach(index.entries) { entry in
                        let active = selected == entry.id
                        Button {
                            if index.jump(to: entry.id, in: markdown) {
                                selected = entry.id
                                didJump()
                            }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                                Text(Layout.level(entry.level)).font(.caption.monospacedDigit())
                                    .foregroundStyle(active ? Ink.accent : Ink.secondary).fixedSize()
                                Text(verbatim: entry.label)
                                    .font(.callout.weight(active ? .semibold : .regular))
                                    .foregroundStyle(active ? Ink.accent : Ink.primary)
                                    .multilineTextAlignment(.leading).lineLimit(Layout.lines)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.leading, CGFloat(entry.level - DocumentMetrics.firstHeading) * Layout.indent)
                            .padding(MistLayout.gap)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(active ? Ink.selected : Color.clear,
                                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(entry.label)
                        .accessibilityLabel(Layout.accessibility(entry))
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .padding(MistLayout.gap)
            }
            .onChange(of: selected, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func load(_ request: Request) async {
        let job = Task.detached(priority: .userInitiated) {
            if request.text.utf16.count > LiveWritingMetrics.asyncThreshold {
                try await Task.sleep(for: LiveWritingMetrics.settle)
            }
            return try WritingOutlineIndex(request.text)
        }
        do {
            let index = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            guard !Task.isCancelled else { return }
            result = (request.editor, index)
            failed = nil
            selected = markdown.view.flatMap { index.section(at: $0.selectedRange().location)?.id }
        } catch is CancellationError { return } catch {
            guard !Task.isCancelled else { return }
            result = nil
            failed = request
            selected = nil
            MarkdownLayout.log.warning("Could not prepare editor outline")
        }
    }
}
