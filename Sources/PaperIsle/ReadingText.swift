import SwiftUI
import AppKit
import IsleCore

struct ReadingFormat: Equatable {
    private enum Layout {
        static let vertical: CGFloat = 34, readingVertical: CGFloat = 32
        static let lineSpacing: CGFloat = 0.4, readingLineSpacing: CGFloat = 0.62
        static let titleGap: CGFloat = 6, readingTitleGap: CGFloat = 16
        static let titleTracking: CGFloat = 1.4
        static let headingStep: CGFloat = 1, readingHeadingStep: CGFloat = 2
    }

    let size: ReadingSize
    let serif: Bool
    let focus: Bool
    let dark: Bool
    var style: PaperStyle = .mist
    var hasActions = false
    var theme: DocumentTheme = .standard
    private var plain: Bool { style == .plain }
    var measure: CGFloat { plain ? PaperReading.lineWidth : Desktop.lineWidth }
    private var points: CGFloat { CGFloat(size.rawValue) }
    var margin: CGFloat {
        if plain { return focus ? PaperReading.inset : PaperReading.narrowInset }
        return focus ? 56 : 38
    }
    var vertical: CGFloat { plain && focus ? PaperReading.top : (focus ? Layout.readingVertical : Layout.vertical) }
    private var small: NSFont { .systemFont(ofSize: 12) }
    private var code: NSFont { .monospacedSystemFont(ofSize: points - 2, weight: .regular) }

    func sharesTypesetting(with previous: Self?) -> Bool {
        guard let previous else { return false }
        return size == previous.size && serif == previous.serif && focus == previous.focus &&
            style == previous.style && hasActions == previous.hasActions && theme == previous.theme
    }

    private func type(_ size: CGFloat, strong: Bool = false) -> NSFont {
        if serif, let face = NSFont(name: "Songti SC", size: size + 1) {
            return strong ? NSFontManager.shared.convert(face, toHaveTrait: .boldFontMask) : face
        }
        return .systemFont(ofSize: size, weight: strong ? .semibold : .regular)
    }

    private struct StyleKey: Hashable {
        let style: ReadingPage.Style
        let depth: Int?
    }

    private func attributes(_ style: ReadingPage.Style, depth: Int?, palette: DocumentPalette?) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = points * (focus ? Layout.readingLineSpacing : Layout.lineSpacing)
        paragraph.paragraphSpacingBefore = 11
        if plain {
            paragraph.lineSpacing = points * (focus ? PaperReading.lineFactor : PaperReading.compactLineFactor)
            paragraph.paragraphSpacingBefore = PaperReading.paragraphSpace
        }
        var color = Ink.primary
        var font = type(points)
        switch style {
        case .info, .title:
            paragraph.alignment = focus && !plain ? .center : .left
            paragraph.paragraphSpacingBefore = style == .info ? 0 : 8
            paragraph.lineSpacing = 4
            if style == .info { font = small; color = Ink.secondary }
            else {
                let title = plain ? (focus ? PaperReading.titleSize : PaperReading.compactTitle) : (serif ? 31 : 27)
                font = type(title, strong: true)
                paragraph.paragraphSpacing = hasActions ? PaperReading.titleGap : (focus ? Layout.readingTitleGap : Layout.titleGap)
            }
        case .heading:
            let delta = plain ? (focus ? PaperReading.headingDelta : PaperReading.compactHeadingDelta)
                : (focus ? Layout.readingHeadingStep : Layout.headingStep)
            font = type(points + delta, strong: true)
            paragraph.paragraphSpacingBefore = plain && focus ? PaperReading.headingSpace : 21
            if plain { paragraph.lineSpacing = PaperReading.lineHeight }
        case .body, .excerpt: break
        case .quote:
            paragraph.firstLineHeadIndent = 16
            paragraph.headIndent = 16
            paragraph.paragraphSpacing = 4
            paragraph.paragraphSpacingBefore = 6
            font = type(points, strong: false)
        case .code:
            font = code
            paragraph.lineSpacing = CodeSurface.spacing
            paragraph.headIndent = CodeSurface.horizontal
            paragraph.firstLineHeadIndent = paragraph.headIndent
            paragraph.tailIndent = -CodeSurface.horizontal
            paragraph.paragraphSpacingBefore = DocumentMetrics.blockGap
            paragraph.paragraphSpacing = .zero
        case .reference, .action, .locator, .citation:
            font = style == .reference ? .systemFont(ofSize: 13, weight: .medium) : small
            paragraph.paragraphSpacingBefore = style == .locator ? 8 : 16
            paragraph.lineSpacing = 3
            color = style == .action && !plain ? Ink.secondary : Ink.accent
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .paragraphStyle: paragraph, .font: font, .foregroundColor: Ink.native(color, style: self.style)
        ]
        if focus, style == .title { attrs[.kern] = plain ? PaperReading.titleTracking : Layout.titleTracking }
        if style == .quote { attrs[.backgroundColor] = Ink.native(Ink.selected, style: self.style).withAlphaComponent(0.48) }
        if let palette {
            let level = depth ?? DocumentMetrics.firstHeading
            let decoration = palette.decoration(level)
            let ink: NSColor
            switch style {
            case .title, .heading:
                font = palette.headingFont(size: points, depth: level, serif: serif)
                ink = decoration == .banner ? .white : palette.heading
                paragraph.alignment = palette.centersHeading(level) ? .center : .left
                if style == .heading {
                    paragraph.paragraphSpacingBefore = DocumentMetrics.headingGap
                    paragraph.paragraphSpacing = DocumentMetrics.gap
                    paragraph.lineSpacing = DocumentMetrics.gap
                    if decoration == .stripe || decoration == .banner {
                        paragraph.headIndent = DocumentMetrics.inset
                        paragraph.firstLineHeadIndent = paragraph.headIndent
                        paragraph.tailIndent = -DocumentMetrics.inset
                    }
                }
            case .body, .excerpt, .quote, .code:
                ink = style == .code ? palette.code : (style == .quote ? palette.quote : palette.body)
                if style != .code {
                    font = palette.font(size: points, strong: false, serif: serif)
                    paragraph.lineSpacing = points * palette.lineFactor
                }
                if style == .quote {
                    // ReadingBodyView paints the entire block, including wrapped lines.
                    attrs[.backgroundColor] = nil
                    paragraph.headIndent = DocumentMetrics.inset
                    paragraph.firstLineHeadIndent = paragraph.headIndent
                    paragraph.tailIndent = -DocumentMetrics.inset
                    paragraph.paragraphSpacingBefore = DocumentMetrics.blockGap
                    paragraph.paragraphSpacing = .zero
                }
            case .info: ink = palette.secondary
            case .reference, .action, .locator, .citation: ink = palette.link
            }
            attrs[.foregroundColor] = ink
            attrs[.font] = font
        }
        return attrs
    }

    func render(_ page: ReadingPage) -> NSAttributedString {
        let text = NSMutableAttributedString(string: page.text)
        let palette = theme.palette
        let characters = text.mutableString
        var cache = [StyleKey: [NSAttributedString.Key: Any]]()
        var continuations = [ReadingPage.Style: NSParagraphStyle]()
        text.beginEditing()
        for (index, run) in page.runs.enumerated() {
            let key = StyleKey(style: run.style, depth: palette == nil ? nil : run.depth)
            let base = cache[key] ?? attributes(run.style, depth: key.depth, palette: palette)
            cache[key] = base
            let range = NSRange(location: run.range.location, length: run.range.length + ReadingPolicy.separator.utf16.count)
            text.setAttributes(base, range: range)
            if run.style == .code, let language = run.language,
               let head = (base[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                if !run.continuesCode {
                    head.paragraphSpacingBefore += CodeSurface.header - DocumentMetrics.gap
                    text.addAttribute(.paragraphStyle, value: head, range: range)
                }
                CodeSyntax.apply(CodeSyntax.tokens(in: characters, range: run.range, language: language),
                                 to: text, palette: palette)
            }
            // A fenced block or quote can contain multiple TextKit paragraphs.
            // Its outer margin belongs only to the first line.
            if run.style == .code || (palette != nil && run.style == .quote) {
                let firstBreak = characters.range(of: ReadingPolicy.separator, options: .literal, range: run.range)
                if run.continuesCode || firstBreak.location != NSNotFound {
                    if continuations[run.style] == nil,
                       let paragraph = (base[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                        paragraph.paragraphSpacingBefore = .zero
                        continuations[run.style] = paragraph
                    }
                    if let continuation = continuations[run.style] {
                        let start = run.continuesCode ? run.range.location : NSMaxRange(firstBreak)
                        text.addAttribute(.paragraphStyle, value: continuation,
                                          range: NSRange(location: start, length: NSMaxRange(range) - start))
                    }
                }
            }
            if run.link != nil {
                text.addAttribute(.link, value: "\(ReadingPolicy.linkScheme)://item/\(index)", range: run.range)
            }
            guard let formatted = run.formatted else { continue }
            var position = run.range.location
            for span in formatted.runs {
                let length = String(formatted[span.range].characters).utf16.count
                defer { position += length }
                guard let intent = span.inlinePresentationIntent, position + length <= NSMaxRange(run.range) else { continue }
                let portion = NSRange(location: position, length: length)
                var face = base[.font] as? NSFont ?? type(points)
                if intent.contains(.code) { face = code }
                if let palette {
                    if intent.contains(.code) {
                        text.addAttributes([.foregroundColor: palette.inlineCode, .backgroundColor: palette.inlineBackground],
                                           range: portion)
                    } else if run.style != .heading, intent.contains(.stronglyEmphasized) || intent.contains(.emphasized) {
                        text.addAttribute(.foregroundColor, value: palette.emphasis, range: portion)
                    }
                }
                if intent.contains(.stronglyEmphasized) { face = NSFontManager.shared.convert(face, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: portion) }
                text.addAttribute(.font, value: face, range: portion)
            }
        }
        for (index, item) in page.documentLinks.enumerated() {
            let name = "\(ReadingPolicy.linkScheme)://document/\(index)"
            var ink = palette?.link ?? Ink.native(Ink.accent, style: style)
            if palette != nil {
                // A link inside a gradient heading needs the same contrast as the heading.
                if let depth = item.headingDepth, palette?.decoration(depth) == .banner { ink = .white }
                text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: item.range)
            }
            text.addAttributes([.link: name, .foregroundColor: ink], range: item.range)
        }
        text.endEditing()
        return text
    }
}

/// Keep search and clipping feedback out of the persisted text and its link ranges.
@MainActor
enum ReadingHighlight {
    private static let clipped = NSColor.systemTeal.withAlphaComponent(0.14)
    private static let match = NSColor.systemYellow.withAlphaComponent(0.18)
    static func apply(to manager: NSLayoutManager, marked: [NSRange], matches: [NSRange], current: NSRange?,
                      style: PaperStyle = .mist, theme: DocumentTheme = .standard) {
        let palette = theme.palette
        let active: [NSAttributedString.Key: Any] = [
            .foregroundColor: palette?.selectionText ?? Ink.native(Ink.accent, style: style),
            .backgroundColor: palette?.selection ?? Ink.native(Ink.selected, style: style)
        ]
        guard let length = manager.textStorage?.length, length > .zero else { return }
        func valid(_ range: NSRange) -> Bool {
            range.location >= .zero && range.length > .zero &&
                range.location <= length && range.length <= length - range.location
        }
        let text = NSRange(location: .zero, length: length)
        for key in active.keys {
            manager.removeTemporaryAttribute(key, forCharacterRange: text)
        }
        for range in marked where valid(range) {
            manager.addTemporaryAttribute(.backgroundColor, value: clipped, forCharacterRange: range)
        }
        for hit in matches where valid(hit) {
            manager.addTemporaryAttribute(.backgroundColor, value: match, forCharacterRange: hit)
        }
        if let current, valid(current) {
            manager.addTemporaryAttributes(active, forCharacterRange: current)
        }
    }
}

@MainActor
final class PageScrollView: NSScrollView {
    var resize: (() -> Void)?
    override func setFrameSize(_ newSize: NSSize) {
        // AppKit may emit bounds changes while it resizes the document view.
        // Freeze the text anchor before those intermediate widths are observed.
        if frame.size != newSize { resize?() }
        super.setFrameSize(newSize)
    }
}

/// Draw only in the whitespace before headings. Attributed ranges, selection,
/// keyboard navigation and the text copied to the clipboard stay unchanged.
@MainActor
final class ReadingBodyView: NSTextView {
    var grids = [MarkdownGrid]()
    var pictures = [MarkdownPicture]()
    var gridTheme = DocumentTheme.standard
    var gridSize = GridMetrics.pointSize

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        _ = MarkdownGrid.draw(grids, in: self, dirty: dirtyRect, theme: gridTheme, size: gridSize)
        _ = MarkdownPicture.draw(pictures, in: self, dirty: dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        if let hit = MarkdownGrid.draw(grids, in: self, dirty: visibleRect, theme: gridTheme,
                                       size: gridSize, hit: convert(event.locationInWindow, from: nil)) {
            window?.makeFirstResponder(self)
            setSelectedRange(hit.range)
            return
        }
        super.mouseDown(with: event)
    }

    private var dividers = [CGFloat]()
    private var decorations: ReadingDecorations?
    private let edgeColor = Ink.native(Ink.edge, style: .plain)

    func setDividers(page: ReadingPage, format: ReadingFormat) {
        dividers.removeAll(keepingCapacity: true)
        defer { needsDisplay = true }
        decorations = ReadingDecorations(page: page, palette: format.theme.palette, view: self)
        guard format.theme.palette == nil, format.style == .plain, format.focus, let manager = layoutManager,
              let storage = manager.textStorage, let title = page.runs.first(where: { $0.style == .title }) else { return }
        let firstBody = NSMaxRange(title.range) + ReadingPolicy.separator.utf16.count
        for run in page.runs where run.style == .heading && run.range.location > firstBody &&
            run.range.location < storage.length {
            let index = manager.glyphIndexForCharacter(at: run.range.location)
            guard index < manager.numberOfGlyphs else { continue }
            let line = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: nil)
            dividers.append(floor(line.minY + textContainerOrigin.y - PaperReading.sectionOffset))
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        decorations?.draw(in: rect)
        guard !dividers.isEmpty, let container = textContainer else { return }
        edgeColor.setFill()
        for y in dividers where y + PaperReading.ruleThickness >= rect.minY {
            if y > rect.maxY { break }
            NSRect(x: textContainerOrigin.x, y: y, width: container.size.width, height: PaperReading.ruleThickness).fill()
        }
    }
}

struct ReadingText: NSViewRepresentable {
    @ObservedObject var session: ReadingSession
    let format: ReadingFormat
    let action: (ReadingLink) -> Void
    let capture: ((NSRange) -> Void)?
    var createTask: ((NSRange) -> Void)? = nil
    var associate: ((NSRange) -> Void)? = nil
    var planSelection: ((NSRange) -> Void)? = nil
    var writing: ((UUID, NSRange) -> Void)? = nil
    var articleActions: PaperArticleActions? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> PageScrollView {
        let scroll = PageScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let view = ReadingBodyView(frame: .zero)
        view.isRichText = true
        view.isEditable = false
        view.isSelectable = true
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        view.drawsBackground = false
        view.delegate = context.coordinator
        scroll.documentView = view
        context.coordinator.attach(scroll, view)
        return scroll
    }

    func updateNSView(_ scroll: PageScrollView, context: Context) {
        context.coordinator.update(session: session, format: format, action: action, capture: capture, createTask: createTask, planSelection: planSelection, associate: associate,
                                   writing: writing, articleActions: articleActions)
    }

    static func dismantleNSView(_ scroll: PageScrollView, coordinator: Coordinator) {
        scroll.resize = nil
        coordinator.detach()
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        private weak var scroll: PageScrollView?
        private weak var view: NSTextView?
        private var canvas: DocumentCanvas?
        private weak var session: ReadingSession?
        private var format: ReadingFormat?
        private var pageID: UUID?
        private var jumpID: UUID?
        private var highlightsID: UUID?
        private var selectedRange: NSRange?
        private var marked = [NSRange]()
        private var capture: ((NSRange) -> Void)?
        private var createTask: ((NSRange) -> Void)?
        private var associate: ((NSRange) -> Void)?
        private var planSelection: ((NSRange) -> Void)?
        private var writing: ((UUID, NSRange) -> Void)?
        private struct WritingTarget {
            let page: UUID
            let range: NSRange
        }
        private var dispatchPending = false
        private var positioning = false
        private var action: ((ReadingLink) -> Void)?
        // Keep the same UTF-16 character and its distance from the viewport edge
        // through reflow. A wider column can put that character on a different line.
        private var position: Int = 0
        private var lineOffset: CGFloat = .zero
        private var requestedMatch: NSRange?
        private var requestedSection: Int?
        private var actionBar: NSHostingView<PaperArticleActions>?

        func attach(_ scroll: PageScrollView, _ view: NSTextView) {
            self.scroll = scroll
            self.view = view
            canvas = DocumentCanvas(view)
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(didScroll),
                name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            scroll.resize = { [weak self] in self?.scheduleLayout() }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            if session?.selectionSource === self { session?.selectionSource = nil }
            session = nil
            action = nil
            capture = nil
            createTask = nil
            planSelection = nil
            associate = nil
            writing = nil
            actionBar?.removeFromSuperview()
            actionBar = nil
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view, let session, session.page.id == pageID else { return }
            let id = session.page.id
            DispatchQueue.main.async { [weak view, weak session] in
                guard let view, let session, session.page.id == id else { return }
                let range = view.selectedRange()
                let next = range.length > 0 && view.selectedRanges.count == 1 ? range : nil
                if session.selectedText != next { session.selectedText = next }
            }
        }

        func owns(_ responder: NSResponder) -> Bool { view === responder }

        func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at index: Int) -> NSMenu? {
            guard capture != nil, textView.selectedRange().length > 0, textView.selectedRanges.count == 1 else { return menu }
            let item = NSMenuItem(title: "摘录所选文字…", action: #selector(captureText), keyEquivalent: "")
            item.target = self
            menu.insertItem(.separator(), at: 0)
            if createTask != nil {
                let task = NSMenuItem(title: TaskLinkPolicy.createMenu, action: #selector(createFromText), keyEquivalent: "")
                task.target = self
                menu.insertItem(task, at: .zero)
            }
            if associate != nil {
                let link = NSMenuItem(title: DocumentTaskUI.selection, action: #selector(attachMaterial), keyEquivalent: "")
                link.target = self
                menu.insertItem(link, at: .zero)
            }
            if planSelection != nil {
                let plan = NSMenuItem(title: PlanPolicy.planSelection, action: #selector(planText), keyEquivalent: "")
                plan.target = self
                menu.insertItem(plan, at: .zero)
            }
            if writing != nil, let pageID, pageID == session?.page.id {
                let tools = NSMenuItem(title: AppleWritingUI.title, action: #selector(writeText(_:)), keyEquivalent: "")
                tools.target = self
                tools.representedObject = WritingTarget(page: pageID, range: textView.selectedRange())
                menu.insertItem(tools, at: .zero)
            }
            menu.insertItem(item, at: .zero)
            return menu
        }

        @objc private func writeText(_ sender: NSMenuItem) {
            guard let target = sender.representedObject as? WritingTarget,
                  target.page == pageID, pageID == session?.page.id,
                  view?.selectedRanges.count == 1, view?.selectedRange() == target.range else { return }
            writing?(target.page, target.range)
        }

        // The SwiftUI toolbar follows selection notifications one run loop later.
        // Recheck the native selection and viewport for both entry points.
        func writingSelection(page: UUID, range: NSRange) -> WritingTextSelection? {
            guard writing != nil, let session, session.selectionSource === self,
                  page == pageID, page == session.page.id,
                  let view, !view.isEditable, !view.isHiddenOrHasHiddenAncestor,
                  view.selectedRanges.count == 1, range == view.selectedRange(),
                  let selection = WritingTextSelection(in: view.string, range: range, revision: page),
                  selection.matches(session.page.text, range: range, revision: page),
                  let manager = view.layoutManager, let container = view.textContainer else { return nil }
            let origin = view.textContainerOrigin
            let viewport = view.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
            guard !viewport.isEmpty else { return nil }
            let glyphs = manager.glyphRange(forBoundingRect: viewport, in: container)
            let visible = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            return NSIntersectionRange(range, visible).length > .zero ? selection : nil
        }

        @objc private func attachMaterial() {
            guard let view, pageID == session?.page.id, view.selectedRanges.count == 1,
                  view.selectedRange().length > .zero else { return }
            associate?(view.selectedRange())
        }

        @objc private func planText() {
            guard let view, pageID == session?.page.id, view.selectedRanges.count == 1,
                  view.selectedRange().length > .zero else { return }
            planSelection?(view.selectedRange())
        }

        @objc private func createFromText() {
            guard let view, pageID == session?.page.id, view.selectedRanges.count == 1,
                  view.selectedRange().length > .zero else { return }
            createTask?(view.selectedRange())
        }

        @objc private func captureText() {
            guard let view, pageID == session?.page.id else { return }
            capture?(view.selectedRange())
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let session, session.page.id == pageID,
                  let event = session.page.link(at: charIndex) else { return true }
            action?(event)
            return true
        }

        func update(session: ReadingSession, format: ReadingFormat, action: @escaping (ReadingLink) -> Void,
                    capture: ((NSRange) -> Void)?, createTask: ((NSRange) -> Void)? = nil,
                    planSelection: ((NSRange) -> Void)? = nil, associate: ((NSRange) -> Void)? = nil,
                    writing: ((UUID, NSRange) -> Void)? = nil,
                    articleActions: PaperArticleActions? = nil) {
            guard let view, let manager = view.layoutManager else { return }
            if self.session !== session, self.session?.selectionSource === self { self.session?.selectionSource = nil }
            self.session = session
            session.selectionSource = self
            self.action = action
            self.capture = capture
            self.createTask = createTask
            self.planSelection = planSelection
            self.associate = associate
            self.writing = writing
            let pageChanged = pageID != session.page.id
            let surface = view as? ReadingBodyView
            let grids = session.page.grids.filter { grid in
                guard !session.matches.ranges.contains(where: grid.intersects),
                      !session.markedText.contains(where: grid.intersects),
                      session.visibleTarget.map(grid.intersects) != true else { return false }
                return pageChanged || !view.selectedRanges.contains { grid.intersects($0.rangeValue) }
            }
            let tablesChanged = surface?.grids.map(\.range) != grids.map(\.range)
            let pictures = MarkdownPicture.reading(session.page, pictures: session.pictures).filter { picture in
                !session.matches.ranges.contains(where: picture.intersects) &&
                !session.markedText.contains(where: picture.intersects)
            }
            let picturesChanged = surface?.pictures.map(\.range) != pictures.map(\.range)
            if pageChanged || tablesChanged || picturesChanged || !format.sharesTypesetting(with: self.format) {
                positioning = true
                if self.format?.theme != format.theme {
                    let colors = format.theme.palette
                    canvas?.apply(colors, to: view)
                    view.linkTextAttributes = [.cursor: NSCursor.pointingHand,
                                               .underlineStyle: colors == nil ? NSUnderlineStyle().rawValue : NSUnderlineStyle.single.rawValue]
                }
                self.format = format
                self.pageID = session.page.id
                self.highlightsID = nil
                if pageChanged {
                    position = session.offset
                    lineOffset = .zero
                }
                let ranges = pageChanged ? [] : view.selectedRanges
                let rendered = format.render(session.page)
                surface?.grids = grids
                surface?.pictures = pictures
                surface?.gridTheme = format.theme
                let size = CGFloat(format.size.rawValue)
                surface?.gridSize = size
                if grids.isEmpty && pictures.isEmpty {
                    view.textStorage?.setAttributedString(rendered)
                } else {
                    let styled = NSMutableAttributedString(attributedString: rendered)
                    for grid in grids { grid.arrange(in: styled, size: size) }
                    for picture in pictures { picture.arrange(in: styled) }
                    view.textStorage?.setAttributedString(styled)
                }
                if !ranges.isEmpty { view.selectedRanges = ranges }
                actionBar?.removeFromSuperview()
                actionBar = nil
                if format.hasActions, let articleActions {
                    let bar = NSHostingView(rootView: articleActions)
                    bar.sizingOptions = []
                    view.addSubview(bar)
                    actionBar = bar
                }
                scheduleLayout()
            } else if self.format?.dark != format.dark {
                // Dynamic AppKit colors resolve at draw time. Retain the selection and scroll anchor.
                self.format = format
                view.needsDisplay = true
            }
            if highlightsID != session.highlightsID || marked != session.markedText || selectedRange != session.visibleTarget {
                if !pageChanged, marked != session.markedText, let selected = session.selectedText,
                   session.markedText.contains(where: { NSIntersectionRange($0, selected).length > 0 }) {
                    view.setSelectedRange(NSRange(location: selected.location, length: 0))
                }
                highlightsID = session.highlightsID
                selectedRange = session.visibleTarget
                marked = session.markedText
                ReadingHighlight.apply(to: manager, marked: marked, matches: session.matches.ranges, current: selectedRange,
                                       style: format.style, theme: format.theme)
            }
            if jumpID != session.jump.id {
                jumpID = session.jump.id
                position = session.jump.offset
                lineOffset = .zero
                requestedMatch = session.jump.match
                requestedSection = session.jump.offset
                scheduleLayout()
            }
        }

        private func scheduleLayout() {
            positioning = true
            guard !dispatchPending else { return }
            dispatchPending = true
            DispatchQueue.main.async { [weak self] in self?.layout() }
        }

        private func layout() {
            dispatchPending = false
            guard let view, let scroll, let format, let session, pageID == session.page.id,
                  let manager = view.layoutManager, let container = view.textContainer,
                  scroll.contentSize.width > 0, scroll.contentSize.height > 0 else { return }
            let width = scroll.contentSize.width
            let inset = max(format.margin, (width - format.measure) / 2)
            view.textContainerInset = NSSize(width: inset, height: format.vertical)
            view.setFrameSize(NSSize(width: width, height: max(scroll.contentSize.height, view.frame.height)))
            manager.ensureLayout(for: container)
            let height = ceil(manager.usedRect(for: container).maxY + format.vertical * 2)
            view.setFrameSize(NSSize(width: width, height: max(scroll.contentSize.height, height)))
            if let surface = view as? ReadingBodyView {
                surface.setDividers(page: session.page, format: format)
            }
            if let bar = actionBar,
               let title = session.page.runs.first(where: { $0.style == .title }),
               title.range.length > .zero, NSMaxRange(title.range) <= (manager.textStorage?.length ?? .zero) {
                let last = manager.glyphIndexForCharacter(at: NSMaxRange(title.range) - 1)
                if last < manager.numberOfGlyphs {
                    let line = manager.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil)
                    let y = view.textContainerOrigin.y + line.maxY + PaperReading.actionTop
                    let contentWidth = max(.zero, width - inset * 2)
                    bar.frame = NSRect(x: view.textContainerOrigin.x, y: ceil(y),
                                       width: contentWidth, height: PaperLayout.actionHeight)
                }
            }
            let index = min(max(0, position), session.page.end)
            var origin: CGFloat = 0
            if index > 0, index < view.string.utf16.count {
                let glyph = manager.glyphIndexForCharacter(at: index)
                if glyph < manager.numberOfGlyphs {
                    let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    let padding = requestedMatch == nil ? 0 : scroll.contentSize.height * 0.32
                    origin = rect.minY + view.textContainerOrigin.y + lineOffset - padding
                }
            }
            requestedMatch = nil
            let limit = max(0, view.bounds.height - scroll.contentSize.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, origin), limit)))
            scroll.reflectScrolledClipView(scroll.contentView)
            positioning = false
            recordScroll(keepAnchor: requestedSection == nil)
        }

        @objc private func didScroll() { recordScroll(keepAnchor: false) }

        private func recordScroll(keepAnchor: Bool) {
            guard !positioning, let view, let session, let scroll, pageID == session.page.id,
                  let manager = view.layoutManager, let container = view.textContainer else { return }
            let y = max(0, scroll.contentView.bounds.minY)
            let available = max(0, view.bounds.height - scroll.contentSize.height)
            let localY = y - view.textContainerOrigin.y
            let index = localY <= 0 ? 0 : manager.characterIndex(for: NSPoint(x: 0, y: localY + 1),
                                                               in: container, fractionOfDistanceBetweenInsertionPoints: nil)
            let visibleOffset = min(index, session.page.end)
            if !keepAnchor {
                position = visibleOffset
                lineOffset = .zero
                if position > .zero, position < (manager.textStorage?.length ?? .zero) {
                    let glyph = manager.glyphIndexForCharacter(at: position)
                    if glyph < manager.numberOfGlyphs {
                        lineOffset = localY - manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                    }
                }
            }
            var visibleMatch = false
            if let match = session.visibleTarget, match.location < view.string.utf16.count {
                let glyph = manager.glyphIndexForCharacter(at: match.location)
                if glyph < manager.numberOfGlyphs {
                    let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    let center = rect.midY + view.textContainerOrigin.y
                    visibleMatch = (y...y + scroll.contentSize.height).contains(center)
                }
            }
            session.scrolled(to: visibleOffset, progress: available > 0 ? min(y / available, 1) : nil,
                             visibleMatch: visibleMatch, jumpTarget: requestedSection)
            requestedSection = nil
        }
    }
}
