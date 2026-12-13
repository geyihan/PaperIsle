import SwiftUI
import Combine
import IsleCore

enum OCRLayout {
    static let menu = "本机文字识别…"
    static let title = "本机文字识别"
    static let symbol = "text.viewfinder"
    static let shortcut: KeyEquivalent = "i"
    static let width: CGFloat = 822
    static let height: CGFloat = 524
    static let sidebar: CGFloat = 254
    static let inset: CGFloat = 18
    static let margin: CGFloat = 12
    static let gap: CGFloat = 8
    static let small: CGFloat = 4
    static let textSize: CGFloat = 15
    static let lineHeight: CGFloat = 4
    static let searchWidth: CGFloat = 174
    static let rowHeight: CGFloat = 56
    static let shortID = 8
    static let rowLimit = 2
    static let firstPage = 1
    static let separator = " · "
    static let copy = "复制本页识别文字"
    static let next = "下一张有识别文字的原页"
    static let prior = "上一张有识别文字的原页"
}

private enum OCRMode: String, CaseIterable {
    case text = "文字", pair = "对照", page = "原页"
}

struct OCRPageMatches: Sendable {
    struct Hit: Sendable {
        let page: Int
        let range: NSRange
    }
    var hits = [Hit]()
    var truncated = false

    init() {}
    init(_ query: String, pages: [OCRPage]) {
        guard !ReadingPolicy.query(query).isEmpty else { return }
        for page in pages {
            if Task.isCancelled { return }
            let matches = ReadingMatches.find(query, in: page.text)
            for range in matches.ranges {
                guard hits.count < ReadingPolicy.matchLimit else { truncated = true; return }
                hits.append(.init(page: page.number, range: range))
            }
            if matches.truncated { truncated = true; return }
        }
    }

    func position(_ page: Int) -> Int { hits.firstIndex { $0.page == page } ?? .zero }

    func step(from selection: Int, backwards: Bool) -> Int {
        guard hits.indices.contains(selection) else { return .zero }
        return (selection + (backwards ? hits.count - 1 : 1)) % hits.count
    }
}

/// Machine text has its own coordinate system. It is never added to the stored
/// document, original text segments, reading history or clipping anchors.
struct OCRInspector: View {
    private typealias Layout = OCRLayout
    let item: OCRItem
    let record: OCRRecord
    var actions: Workspace?
    @UIState private var number: Int
    @UIState private var query: String
    @UIState private var mode: OCRMode
    @UIState private var matches = OCRPageMatches()
    @UIState private var selection = 0
    @FocusState private var searching: Bool

    init(item: OCRItem, record: OCRRecord, target: OCRFocus? = nil, actions: Workspace? = nil) {
        self.item = item
        self.record = record
        self.actions = actions
        let page = target?.page ?? record.pages.first?.number ?? Layout.firstPage
        _number = UIState(initialValue: page)
        _query = UIState(initialValue: target?.term ?? "")
        _mode = UIState(initialValue: actions == nil ? .text : .pair)
    }

    private var visible: OCRPage? { record.pages.first { $0.number == number } }
    private var current: OCRPageMatches.Hit? {
        matches.hits.indices.contains(selection) ? matches.hits[selection] : nil
    }

    var body: some View {
        VStack(spacing: Layout.gap) {
            navigation
            search
            Divider()
            if let visible {
                HStack(spacing: .zero) {
                    if mode != .text {
                        OCROriginalPage(item: item, number: visible.number)
                            .id(visible.number)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if mode == .pair { Divider() }
                    if mode != .page {
                        OCRTextView(page: visible, selected: current?.page == visible.number ? current?.range : nil)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .onReceive(actions?.readingActions.eraseToAnyPublisher() ?? Empty<ReadingAction, Never>().eraseToAnyPublisher()) { action in
            guard actions?.panel == nil else { return }
            switch action {
            case .find: searching = true
            case .next, .previous: step(action == .previous)
            case .start: number = record.pages.first?.number ?? number
            default: break
            }
        }
        .onChange(of: number) { _, value in
            guard current?.page != value, let first = matches.hits.firstIndex(where: { $0.page == value }) else { return }
            selection = first
        }
        .task(id: query) { [query] in
            matches = .init()
            selection = .zero
            guard !ReadingPolicy.query(query).isEmpty else { return }
            let pages = record.pages
            let worker = Task.detached(priority: .userInitiated) { OCRPageMatches(query, pages: pages) }
            let found = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            matches = found
            selection = found.position(number)
            if let current { number = current.page }
        }
    }

    private var navigation: some View {
        HStack(spacing: Layout.small) {
            let previous = record.pages.last { $0.number < number }
            let next = record.pages.first { $0.number > number }
            IconButton("chevron.left", Layout.prior) { if let previous { number = previous.number } }
                .disabled(previous == nil)
            Picker("原件页码", selection: $number) {
                ForEach(record.pages, id: \.number) { part in
                    Text(OCRRules.page(part.number)).tag(part.number)
                }
            }.labelsHidden().fixedSize()
            Text("/ \(record.pageCount)").font(.callout).foregroundStyle(Ink.secondary)
            IconButton("chevron.right", Layout.next) { if let next { number = next.number } }
                .disabled(next == nil)
            Spacer(minLength: .zero)
            Picker("识别视图", selection: $mode) {
                ForEach(OCRMode.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
    }

    private var search: some View {
        HStack(spacing: Layout.small) {
            TextField("查找识别文字", text: $query).textFieldStyle(.roundedBorder)
                .focused($searching).onSubmit { step(false) }
                .onChange(of: query) { _, value in
                    if value.count > Policy.maxQuery { query = String(value.prefix(Policy.maxQuery)) }
                }
            if !query.isEmpty {
                if ReadingPolicy.query(query).isEmpty {
                    Text("输入无效").help(OCRRules.invalidQuery)
                } else if matches.hits.isEmpty {
                    Text("未找到")
                } else {
                    Text("\(selection + 1) / \(matches.hits.count)" + (matches.truncated ? "+" : ""))
                        .monospacedDigit()
                }
                IconButton("chevron.up", "上一处") { step(true) }.disabled(current == nil)
                IconButton("chevron.down", "下一处") { step(false) }.disabled(current == nil)
                IconButton("xmark", "清空查找") { query = "" }
            }
            IconButton("doc.on.doc", Layout.copy) { if let visible { FilePanels.copy(visible.text) } }
        }.font(.callout).foregroundStyle(Ink.secondary)
    }

    private func step(_ backwards: Bool) {
        guard current != nil else { return }
        selection = matches.step(from: selection, backwards: backwards)
        if let current { number = current.page }
        if mode == .page { mode = .pair }
    }
}

private struct OCROriginalPage: View {
    let item: OCRItem
    let number: Int
    @UIState private var image: CGImage?
    @UIState private var error: String?
    @UIState private var zoomed = false

    var body: some View {
        Group {
            if let image {
                Group {
                    if zoomed {
                        ScrollView([.vertical, .horizontal]) {
                            Image(decorative: image, scale: 1)
                        }
                    } else {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    IconButton(zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass", zoomed ? "适合窗口" : "放大原页") {
                        zoomed.toggle()
                    }.background(.regularMaterial, in: Circle()).padding(OCRLayout.gap)
                }
            } else if let error {
                Text(error).font(.callout).foregroundStyle(Ink.accent)
                    .multilineTextAlignment(.center).padding(OCRLayout.gap)
            } else { ProgressView().controlSize(.small) }
        }
        .task(id: number) { [item, number] in
            let worker = Task.detached(priority: .userInitiated) {
                try OCRRecognizer.preview(item.bytes(), for: item.source, page: number)
            }
            do {
                let value = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                if !Task.isCancelled { image = value }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct OCRTextView: NSViewRepresentable {
    let page: OCRPage
    let selected: NSRange?

    final class Coordinator {
        var page: OCRPage?
        var selected: NSRange?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: OCRLayout.gap, height: OCRLayout.gap)
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let previous = context.coordinator
        guard let view = scroll.documentView as? NSTextView,
              previous.page != page || previous.selected != selected else { return }
        let full = NSRange(location: .zero, length: page.text.utf16.count)
        if previous.page != page {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = OCRLayout.lineHeight
            let content = NSAttributedString(string: page.text, attributes: [
                .font: NSFont.systemFont(ofSize: OCRLayout.textSize), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ])
            view.textStorage?.setAttributedString(content)
            view.scrollToBeginningOfDocument(nil)
        }
        previous.page = page
        previous.selected = selected
        view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        guard let selected, selected.length > 0, selected.location >= 0,
              selected.location <= full.length, selected.length <= full.length - selected.location else { return }
        view.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.findHighlightColor, forCharacterRange: selected)
        view.layoutManager?.addTemporaryAttribute(.foregroundColor, value: NSColor.black, forCharacterRange: selected)
        view.scrollRangeToVisible(selected)
    }
}
