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
