import AppKit
import IsleCore

/// Source ranges are short-lived. Only a complete, currently parsed pair of
/// fences may be copied or edited, never a guessed closing marker.
enum MarkdownCodeAction {
    static let languages = ["go", "sh", "bash", "zsh", "swift", "python", "java", "javascript",
                            "typescript", "json", "sql", "yaml", "c", "cpp", "rust", "html", "css"]
    static let copy = "复制代码", choose = "代码语言", plain = "纯文本"
    static let copyWidth: CGFloat = 72
    static let tab = "\t"
    static let indent = "    "
    static let pairs: [Character: Character] = ["{": "}", "[": "]", "(": ")"]

    enum Action { case copy, language(String) }
    struct Request {
        let revision: UUID
        let opening: NSRange
        let action: Action
    }

    static func body(in text: String, block: LiveCodeBlock) throws -> String {
        try MarkdownPolicy.check(block.opening, in: text)
        try MarkdownPolicy.check(block.closing, in: text)
        let start = NSMaxRange(block.opening)
        guard start <= block.closing.location else { throw MarkdownPolicy.stale }
        var code = (text as NSString).substring(with: NSRange(start..<block.closing.location))
        if code.last?.isNewline == true { code.removeLast() }
        return code
    }

    static func change(in text: String, block: LiveCodeBlock, to value: String, selection: NSRange) throws -> MarkdownEdit {
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.check(selection, in: text)
        try MarkdownPolicy.check(block.opening, in: text)
        guard value.isEmpty || languages.contains(value) else { throw MarkdownPolicy.stale }
        let raw = (text as NSString).substring(with: block.opening)
        let line = raw.drop(while: ChecklistSyntax.spaces.contains)
        guard let marker = line.first, WikiLinks.Fence(line) != nil else { throw MarkdownPolicy.stale }
        let tail = line.drop(while: { $0 == marker }).drop(while: ChecklistSyntax.spaces.contains)
        let tag = tail.prefix { !$0.isWhitespace }
        // An unrecognized info string may contain attributes. Refuse to
        // discard it or reinterpret trailing options as a new language.
        guard tag.isEmpty || CodeSyntax.language(line) != nil,
              !value.isEmpty || tail.dropFirst(tag.count).allSatisfy(\.isWhitespace) else {
            throw Problem("代码块带有额外的语言选项，请在源码中修改。")
        }
        let location = block.opening.location + raw[..<tag.startIndex].utf16.count
        let range = NSRange(location: location, length: tag.utf16.count)
        func adjusted(_ offset: Int) -> Int {
            if offset < location { return offset }
            return max(location, offset + value.utf16.count - range.length)
        }
        let next = NSRange(adjusted(selection.location)..<adjusted(NSMaxRange(selection)))
        let edit = MarkdownEdit(range: range, replacement: value, selection: next)
        _ = try edit.applying(to: text)
        return edit
    }

    static func newline(in text: String, selection: NSRange) throws -> MarkdownEdit? {
        guard selection.length == .zero else { return nil }
        try MarkdownPolicy.check(selection, in: text)
        let source = text as NSString
        var start = Int.zero, end = Int.zero, content = Int.zero
        source.getLineStart(&start, end: &end, contentsEnd: &content, for: selection)
        guard selection.location <= content else { return nil }
        let before = source.substring(with: NSRange(start..<selection.location))
        let leading = String(before.prefix(while: ChecklistSyntax.spaces.contains))
        let closer = before.last.flatMap { pairs[$0] }
        let extra = closer != nil
        guard !leading.isEmpty || extra else { return nil }
        let ending = content == end ? "\n" : source.substring(with: NSRange(content..<end))
        let unit = leading.hasPrefix(tab) ? tab : indent
        let insertion = ending + leading + (extra ? unit : "")
        let following = source.substring(with: NSRange(selection.location..<content))
        let pair = extra && following.first == closer
        let edit = MarkdownEdit(range: selection, replacement: insertion + (pair ? ending + leading : ""),
                                selection: NSRange(location: selection.location + insertion.utf16.count, length: .zero))
        _ = try edit.applying(to: text)
        return edit
    }
}

extension MarkdownTextView {
    private typealias Code = MarkdownCodeAction

    func codeMenu(for event: NSEvent, headerOnly: Bool) -> NSMenu? {
        guard isEditable, typography.live, let session = delegate as? MarkdownSession,
              !session.hasPendingInput, !session.finding, session.writingTarget === self,
              let blocks = typography.plan?.codeBlocks, !blocks.isEmpty else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let offset = characterIndexForInsertion(at: point)
        guard let block = blocks.first(where: { NSLocationInRange(offset, $0.range) }),
              let rect = block.bounds(in: self), rect.contains(point) else { return nil }
        if headerOnly {
            guard typography.isFolded(block.opening), point.y < rect.minY + CodeSurface.header else { return nil }
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, action: Code.Action, selected: Bool = false) {
            let item = NSMenuItem(title: title, action: #selector(codeAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Code.Request(revision: session.writingRevision, opening: block.opening, action: action)
            if selected { item.state = .on }
            menu.addItem(item)
        }
        add(Code.copy, action: .copy)
        if headerOnly && point.x >= rect.maxX - Code.copyWidth { return menu }
        menu.addItem(.separator())
        add(Code.plain, action: .language(""), selected: block.language == nil)
        for name in Code.languages { add(name, action: .language(name), selected: block.language == name) }
        return menu
    }

    @objc func codeAction(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? MarkdownCodeAction.Request,
              let session = delegate as? MarkdownSession else { return }
        session.editCode(request)
    }
}
