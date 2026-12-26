import AppKit
import IsleCore

enum PictureEditing {
    static let resize = "调整图片宽度"
    static let drop = "拖入图片"
    static let automatic = "自动适应"
    static let widths = [120, 240, 320, 480, 640, 720]
    static let dragTypes = ImagePaste.fileTypes + [.fileURL]

    static func accepts(_ board: NSPasteboard) -> Bool {
        guard board.pasteboardItems?.count == ImagePaste.single else { return false }
        if let value = board.string(forType: .fileURL) {
            guard let url = URL(string: value), url.isFileURL else { return false }
            return NoteImage.isImage(url.lastPathComponent)
        }
        return board.availableType(from: ImagePaste.fileTypes) != nil
    }

    static func move(in source: String, range: NSRange, before offset: Int) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(source)
        try MarkdownPolicy.check(range, in: source)
        let line = (source as NSString).substring(with: range)
        guard NoteImage.destination(line) != nil else { throw NoteImage.invalid }
        guard let edit = try MarkdownLineMove.edit(in: source, line: range, before: offset) else { return nil }
        let moved = try edit.applying(to: source)
        let end = edit.selection.location
        guard end >= range.length else { throw MarkdownPolicy.stale }
        let destination = NSRange(location: end - range.length, length: range.length)
        try MarkdownPolicy.check(destination, in: moved)
        let layout = try LiveMarkdown(moved)
        guard (moved as NSString).substring(with: destination).utf8.elementsEqual(line.utf8),
              layout.lines.contains(where: { $0.range.location == destination.location && $0.block == .body }),
              !layout.tables.contains(where: { NSIntersectionRange($0.range, destination).length > .zero }),
              try MarkdownTable.parse(source).map(\.rows) == layout.tables.map(\.rows)
        else { throw Problem("请将图片拖到代码块和表格外的段落之间。") }
        return edit
    }

    struct Request {
        let revision: UUID
        let range: NSRange
        let width: Int?

        func edit(in source: String, revision: UUID) throws -> MarkdownEdit {
            guard self.revision == revision else { throw MarkdownPolicy.stale }
            try MarkdownPolicy.check(range, in: source)
            let replacement = try NoteImage.resizing((source as NSString).substring(with: range), to: width)
            let caret = NSRange(location: range.location + replacement.utf16.count, length: .zero)
            let edit = MarkdownEdit(range: range, replacement: replacement, selection: caret)
            _ = try edit.applying(to: source)
            return edit
        }
    }
}

extension MarkdownTextView {
    func pictureMenu(for event: NSEvent) -> NSMenu? {
        guard isEditable, typography.live, let session = delegate as? MarkdownSession,
              !session.hasPendingInput, let hit = MarkdownPicture.draw(typography.pictures, in: self,
                dirty: visibleRect, hit: convert(event.locationInWindow, from: nil)),
              let picture = typography.pictures.first(where: { $0.range == hit }) else { return nil }
        let menu = NSMenu()
        let title = NSMenuItem()
        title.title = PictureEditing.resize
        menu.addItem(title)
        menu.addItem(.separator())
        for width in [nil] + PictureEditing.widths.map(Optional.some) {
            let item = NSMenuItem(title: width.map { "\($0) px" } ?? PictureEditing.automatic,
                                  action: #selector(resizePicture(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = PictureEditing.Request(revision: session.writingRevision, range: hit, width: width)
            item.state = width == picture.displayWidth ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func resizePicture(_ item: NSMenuItem) {
        guard let request = item.representedObject as? PictureEditing.Request,
              let session = delegate as? MarkdownSession else { return }
        session.resizePicture(request)
    }
}
