import AppKit
import ImageIO
import UniformTypeIdentifiers
import IsleCore
import IsleStorage

enum ImagePaste {
    static let title = "粘贴图片"
    static let importHint = "Markdown 中单独成行的相对图片会随正文导入。请同时勾选图片，未引用的图片将单独成篇。"
    static func importResult(_ count: Int, remaining: Int) -> String {
        "已导入 \(count) 篇文档，另有 \(remaining) 份配图或重复资料。"
    }
    static let line = "\n"
    static let gap = line + line
    static let mixed = Problem("请选择一张图片粘贴，多份资料可使用「添加资料」。")
    static let fileTypes: [NSPasteboard.PasteboardType] = [.png, .init(UTType.jpeg.identifier), .tiff]
    static let pngName = NoteImage.label + "." + NoteImage.png
    static let single = 1

    static func accepts(_ board: NSPasteboard) -> Bool {
        board.availableType(from: fileTypes + [.fileURL]) != nil
    }

    /// A file URL takes priority over the Finder icon in the TIFF flavour.
    /// Never treat ordinary clipboard text as authority to read a path.
    static func read(_ board: NSPasteboard) throws -> NoteImage? {
        if let value = board.string(forType: .fileURL) {
            guard let url = URL(string: value), url.isFileURL else { throw NoteImage.invalid }
            guard NoteImage.isImage(url.lastPathComponent) else { return nil }
            guard board.pasteboardItems?.count == single else { throw mixed }
            return try NoteImage(file: url)
        }
        guard let type = board.availableType(from: fileTypes) else { return nil }
        guard let data = board.data(forType: type), !data.isEmpty, data.count <= Policy.maxBytes else {
            throw NoteImage.invalid
        }
        if type == .png { return try NoteImage(bytes: data, name: pngName) }
        if type != .tiff { return try NoteImage(bytes: data, name: NoteImage.label + "." + NoteImage.jpeg) }
        // Screenshots and AppKit selections frequently only advertise TIFF.
        // Validate before decoding, then write a portable PNG with transparency.
        _ = try NoteImage(bytes: data, name: NoteImage.label + "." + NoteImage.tiff)
        let output = NSMutableData()
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let pixels = CGImageSourceCreateImageAtIndex(src, .zero, nil),
              let dest = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, single, nil) else {
            throw NoteImage.invalid
        }
        CGImageDestinationAddImage(dest, pixels, nil)
        guard CGImageDestinationFinalize(dest) else { throw NoteImage.invalid }
        return try NoteImage(bytes: output as Data, name: pngName)
    }

    static func edit(path: String, in text: String, selection: NSRange) throws -> MarkdownEdit {
        try MarkdownPolicy.check(selection, in: text)
        let label = "![\(NoteImage.label)](\(path))"
        guard NoteImage.destination(label) == path else { throw NoteImage.invalid }
        let source = text as NSString
        let left = source.substring(to: selection.location)
        let right = source.substring(from: NSMaxRange(selection))
        // Reuse existing blank lines, including CRLF. Move the caret past
        // them so subsequent typing never becomes part of the image line.
        let missingBefore = left.isEmpty ? .zero : gap.count - left.reversed().prefix(gap.count).prefix(while: \.isNewline).count
        let reused = right.prefix(gap.count).prefix(while: \.isNewline)
        let replacement = String(repeating: line, count: missingBefore) + label +
            String(repeating: line, count: gap.count - reused.count)
        let location = selection.location + replacement.utf16.count + reused.utf16.count
        let edit = MarkdownEdit(range: selection, replacement: replacement,
                                selection: NSRange(location: location, length: .zero))
        _ = try edit.applying(to: text)
        return edit
    }
}

extension ImagePaste {
    /// Only a source that already belongs to the document being copied can
    /// supply missing pixels. Never search other mounted libraries by digest.
    static func forCopy(body: String, pasted: [NoteImage], document: UUID, in source: Library?) throws -> [NoteImage] {
        let missing = NoteImage.referenced(in: body).subtracting(pasted.map(\.path))
        guard !missing.isEmpty else { return pasted }
        guard let source, let owner = source.documents.first(where: { $0.id == document }) else { throw NoteImage.missing }
        var result = pasted
        for item in owner.sources {
            guard let path = NoteImage.path(for: item), missing.contains(path) else { continue }
            try Task.checkCancellation()
            let data = try LibraryStore.noteImage(item, document: document, in: source)
            result.append(try NoteImage(bytes: data, name: item.name))
        }
        guard missing.isSubset(of: Set(result.map(\.path))) else { throw NoteImage.missing }
        return result
    }
}
