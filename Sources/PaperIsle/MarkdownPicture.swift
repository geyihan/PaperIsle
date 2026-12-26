import AppKit
import ImageIO
import IsleCore
import IsleStorage

/// A small, document-local set of verified thumbnails. Never use a Markdown
/// destination to fetch data. The manifest and explicit pasted bytes are the
/// only two sources of authority.
struct PictureRequest: Hashable {
    let owner: UUID
    let library: UUID?
    let root: URL?
    let sources: [Source]
    let pending: [String]

    init(_ doc: Document, in library: Library?, pasted: [NoteImage]) {
        owner = doc.id
        self.library = library?.id
        root = library?.root
        sources = doc.sources.filter { source in
            guard let path = NoteImage.path(for: source) else { return false }
            return NoteImage.used(path, in: doc.body)
        }
        pending = pasted.map(\.path)
    }

    var empty: Bool { sources.isEmpty && pending.isEmpty }

    func load(in library: Library?, pasted: [NoteImage]) async -> [String: CGImage] {
        guard !empty, sources.count + pasted.count <= Policy.maxFiles else { return [:] }
        let job = Task.detached(priority: .userInitiated) {
            var result = [String: CGImage]()
            func add(_ data: Data, at path: String) throws {
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: PictureLayout.maxPixelSize
                ] as CFDictionary
                guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(src, .zero, options)
                else { throw NoteImage.invalid }
                result[path] = thumbnail
            }
            if let library, self.library == library.id, root == library.root {
                for source in sources {
                    guard !Task.isCancelled, let path = NoteImage.path(for: source) else { break }
                    do { try add(LibraryStore.noteImage(source, document: owner, in: library), at: path) }
                    catch { MarkdownLayout.log.warning("Saved picture unavailable, retained source text") }
                }
            }
            for image in pasted where !Task.isCancelled && pending.contains(image.path) {
                do { try add(image.bytes, at: image.path) }
                catch { MarkdownLayout.log.warning("Pasted picture thumbnail unavailable") }
            }
            return result
        }
        return await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
    }
}

enum PictureLayout {
    static let maxPixelSize = 1_440
    static let width: CGFloat = 720, height: CGFloat = 440
    static let padding: CGFloat = 6, minimum: CGFloat = 22
    static let center: CGFloat = 0.5
    static let double: CGFloat = 2
}

struct PictureSet {
    let request: PictureRequest?
    let images: [String: NSImage]
    static let empty = PictureSet(request: nil, images: [:])

    @MainActor static func load(_ request: PictureRequest, in library: Library?, pasted: [NoteImage]) async -> Self {
        let data = await request.load(in: library, pasted: pasted)
        return Self(request: request, images: data.mapValues { NSImage(cgImage: $0, size: .zero) })
    }
}

/// Reserve a line fragment without replacing any backing Markdown. Restoring
/// text attributes makes the URL editable at its original UTF-16 coordinates.
struct MarkdownPicture {
    private typealias Layout = PictureLayout
    let range: NSRange
    let image: NSImage
    let displayWidth: Int?

    init?(range: NSRange, text: NSString, pictures: PictureSet) {
        guard range.location >= .zero, range.length > .zero, NSMaxRange(range) <= text.length,
              let path = NoteImage.destination(text.substring(with: range)),
              let image = pictures.images[path], image.size.width > .zero, image.size.height > .zero else { return nil }
        var end = range.location
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: range.location, length: .zero))
        guard end > range.location else { return nil }
        self.range = NSRange(location: range.location, length: min(end, NSMaxRange(range)) - range.location)
        self.image = image
        displayWidth = NoteImage.displayWidth(in: text.substring(with: range))
    }

    func intersects(_ selection: NSRange) -> Bool {
        selection.length > .zero ? NSIntersectionRange(selection, range).length > .zero :
            selection.location > range.location && selection.location < NSMaxRange(range)
    }

    func fitted(width: CGFloat) -> NSSize {
        let size = image.size
        if let displayWidth {
            let target = min(CGFloat(displayWidth), width, Layout.width)
            let factor = min(Layout.height / size.height, target / size.width)
            return NSSize(width: size.width * factor, height: size.height * factor)
        }
        let factor = min(1, Layout.height / size.height, min(Layout.width, width) / size.width)
        return NSSize(width: size.width * factor, height: size.height * factor)
    }

    func arrange(in text: NSMutableAttributedString) {
        guard NSMaxRange(range) <= text.length else { return }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = max(Layout.minimum, fitted(width: Layout.width).height + Layout.padding * Layout.double)
        style.maximumLineHeight = style.minimumLineHeight
        style.lineBreakMode = .byClipping
        let line = text.mutableString.lineRange(for: range)
        text.addAttributes([.paragraphStyle: style, .foregroundColor: NSColor.clear,
                            .font: NSFont.systemFont(ofSize: GridMetrics.line)], range: line)
    }

    @MainActor static func draw(_ items: [Self], in view: NSTextView, dirty: NSRect, hit: NSPoint? = nil,
                                hitFrame: ((NSRect) -> Void)? = nil) -> NSRange? {
        guard !items.isEmpty, let manager = view.layoutManager, let container = view.textContainer,
              let storage = view.textStorage else { return nil }
        let origin = view.textContainerOrigin
        let inset = container.lineFragmentPadding
        let width = container.size.width - inset * Layout.double
        guard width.isFinite, width > .zero else { return nil }
        let local = dirty.offsetBy(dx: -origin.x, dy: -origin.y)
        let visible = manager.characterRange(forGlyphRange: manager.glyphRange(forBoundingRect: local, in: container),
                                             actualGlyphRange: nil)
        for item in items where NSIntersectionRange(visible, item.range).length > .zero {
            guard NSMaxRange(item.range) <= storage.length else { continue }
            let glyph = manager.glyphIndexForCharacter(at: item.range.location)
            let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let size = item.fitted(width: width)
            let rect = NSRect(x: origin.x + inset, y: origin.y + fragment.midY - size.height * Layout.center,
                              width: size.width, height: size.height)
            if let hit {
                if rect.contains(hit) { hitFrame?(rect); return item.range }
            } else if rect.intersects(dirty) {
                item.image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                if view is MarkdownTextView, view.isEditable { PictureDrag.drawHandle(rect) }
            }
        }
        return nil
    }

    static func reading(_ page: ReadingPage, pictures: PictureSet) -> [Self] {
        guard !pictures.images.isEmpty, page.sourceID == nil else { return [] }
        let text = page.text as NSString
        var result = [Self]()
        for run in page.runs where run.style == .body {
            var index = run.range.location
            while index < NSMaxRange(run.range) && index < text.length {
                var end = index
                text.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: index, length: .zero))
                guard end > index else { break }
                let range = NSRange(location: index, length: min(end, NSMaxRange(run.range)) - index)
                if let item = Self(range: range, text: text, pictures: pictures) { result.append(item) }
                index = end
            }
        }
        return result
    }
}
