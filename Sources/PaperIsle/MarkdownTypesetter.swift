import AppKit

enum LiveWritingMetrics {
    static let headingSizes: [CGFloat] = [28, 23, 19, 17, 16, 15]
    static let paragraphGap: CGFloat = 4, headingGap: CGFloat = 7, headingAfter: CGFloat = 6, listGap: CGFloat = 3
    static let indent: CGFloat = 23, codeSize: CGFloat = 14, obliqueness: CGFloat = 0.22
    static let markerSize: CGFloat = 14, markerGap: CGFloat = 7, bulletSize: CGFloat = 5
    static let checkRadius: CGFloat = 4, edge: CGFloat = 1.25, hitSlop: CGFloat = 2
    static let quoteOpacity: CGFloat = 0.08, codeOpacity: CGFloat = 0.12
    static let highlightOpacity: CGFloat = 0.38
    static let checkSymbol = "checkmark"
    static let asyncThreshold = 4_096
    static let singleSelection = 1
    static let editNeighbour = 1
    static let settle: Duration = .milliseconds(70)
}

/// TextKit keeps every source character, including delimiters, in its original
/// position. Only glyphs change when the insertion point moves into a token.
@MainActor final class MarkdownTypesetter: NSObject, @preconcurrency NSLayoutManagerDelegate,
                                                     @preconcurrency NSTextStorageDelegate {
    private typealias Metrics = LiveWritingMetrics
    private var source: String?
    private var theme: DocumentTheme?
    private(set) var live = false
    private(set) var plan: LiveMarkdown?
    private(set) var grids = [MarkdownGrid]()
    private(set) var pictures = [MarkdownPicture]()
    private var pictureRequest: PictureRequest?
    private var hidden = IndexSet()
    private var formulas = [Int: FormulaGlyph]()
    private var folded = Set<Int>()
    func isFolded(_ line: NSRange) -> Bool { folded.contains(line.location) }
    private var blocks = [LiveMarkdown.Line]()
    private var pending: Task<Void, Never>?
    private var rendering = false
    private var showingSource = false
    private var appliedSelection: NSRange?
    private var dirty: NSRange?
    private var lineLocal = false
    private(set) var styledRange: NSRange?

    func stop() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        // An unfinished parse cannot satisfy the next visible update. Keep
        // completed plans and their glyphs intact while the tab is hidden.
        source = nil
    }

    func update(_ view: MarkdownTextView, live: Bool, finding: Bool) {
        guard !rendering, !view.updatingMark, !view.hasMarkedText() else { return }
        showingSource = finding
        let body = view.string
        if self.live == live, theme == view.theme, pictureRequest == view.pictures.request,
           source?.utf8.elementsEqual(body.utf8) == true {
            reveal(in: view)
            return
        }

        stop()
        let wasLive = self.live
        if !live || theme != view.theme || pictureRequest != view.pictures.request { lineLocal = false }
        self.live = live
        theme = view.theme
        pictureRequest = view.pictures.request
        source = body
        plan = nil
        view.layoutManager?.delegate = live ? self : nil
        view.textStorage?.delegate = live ? self : nil
        if !live {
            if wasLive { paint(nil, in: view) }
            return
        }
        if body.utf16.count <= Metrics.asyncThreshold {
            paint(try? LiveMarkdown(body), in: view)
            return
        }

        // Keep stable lines in place during continuous input. A queued parse
        // can only paint the revision that it was created for.
        let parse = Task.detached(priority: .userInitiated) {
            try await Task.sleep(for: Metrics.settle)
            return try LiveMarkdown(body)
        }
        pending = Task { [weak self, weak view] in
            let result = await withTaskCancellationHandler {
                try? await parse.value
            } onCancel: { parse.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            guard let view, self.live, !view.hasMarkedText(), !view.updatingMark,
                  body.utf8.elementsEqual(view.string.utf8) else {
                self.source = nil
                return
            }
            self.paint(result, in: view)
            view.inlineTable.resume(in: view)
        }
    }

    func suspend() {
        // Composition can begin while an earlier edit is still being parsed.
        // Its temporary attributes must never become a local paint baseline.
        dirty = nil
        lineLocal = false
        invalidatePlan()
    }

    private func invalidatePlan() {
        guard live else { return }
        stop()
        source = nil
        plan = nil
    }

    // NSTextStorage reports the post-edit range. Move existing masks and
    // decorations with untouched text until the IME or delayed parse finishes.
    // Inserted text, in particular marked text, must never inherit a mask.
    func textStorage(_ storage: NSTextStorage, willProcessEditing actions: NSTextStorageEditActions,
                     range changed: NSRange, changeInLength delta: Int) {
        guard actions.contains(.editedCharacters), !rendering else { return }
        // An expanded blank line can change height when the selection moves.
        // Untracked changes (including the start of composition) need a full paint.
        if let plan {
            if plan.spacers.count != folded.count { lineLocal = false }
        } else if dirty == nil { lineLocal = false }
        invalidatePlan()
        pictures.removeAll()
        formulas.removeAll()
        let end = NSMaxRange(changed) - delta
        guard changed.location >= .zero, end >= changed.location, NSMaxRange(changed) <= storage.length else {
            lineLocal = false
            dirty = nil
            hidden.removeAll()
            blocks.removeAll()
            grids.removeAll()
            return
        }
        if lineLocal {
            // Between two paints the parse can be cancelled many times. Keep
            // the union in post-edit coordinates, even when editing backwards.
            if let prior = dirty {
                let lower = min(prior.location, changed.location)
                let upper = max(NSMaxRange(prior) + delta, NSMaxRange(changed))
                dirty = NSRange(lower..<upper)
            } else { dirty = changed }
        }
        grids = grids.compactMap { grid in
            if NSMaxRange(grid.range) <= changed.location { return grid }
            if grid.range.location >= end {
                return MarkdownGrid(grid.table, offset: grid.offset + delta)
            }
            return nil
        }
        hidden.remove(integersIn: changed.location..<end)
        hidden.shift(startingAt: end, by: delta)
        blocks = blocks.compactMap { line in
            if NSMaxRange(line.range) <= changed.location { return line }
            var range = line.range
            var prefix = line.prefix
            if range.location >= end {
                range.location += delta
                prefix?.location += delta
            } else {
                guard end <= NSMaxRange(range), changed.location >= (prefix.map(NSMaxRange) ?? range.location)
                else { return nil }
                range.length += delta
            }
            guard range.length > .zero, NSMaxRange(range) <= storage.length else { return nil }
            return LiveMarkdown.Line(range: range, prefix: prefix, block: line.block, spans: [])
        }
    }

    // Only line-local styles survive edits without recomputing surrounding
    // attributes. Both the old and new plans must meet these conditions.
    private func canStyleLines(in view: MarkdownTextView, length: Int) -> Bool {
        guard length > Metrics.asyncThreshold, let plan, plan.tables.isEmpty, plan.codeBlocks.isEmpty,
              view.pictures.images.isEmpty else { return false }
        return !plan.lines.contains { line in
            line.block == .fence || line.block == .code || line.block == .rule ||
                line.spans.contains { $0.style == .formula }
        }
    }

    private func paintRange(in storage: NSTextStorage, previous: IndexSet) -> NSRange {
        let whole = NSRange(location: .zero, length: storage.length)
        guard let dirty, lineLocal, plan?.spacers.count == folded.count,
              NSMaxRange(dirty) <= storage.length else { return whole }
        // Include both sides of a deletion, split CRLF or paragraph join.
        let lower = max(.zero, dirty.location - Metrics.editNeighbour)
        let upper = min(storage.length, NSMaxRange(dirty) + Metrics.editNeighbour)
        let range = storage.mutableString.lineRange(for: NSRange(lower..<upper))
        // TextKit normalizes paragraph styles beyond soft line breaks.
        guard storage.mutableString.paragraphRange(for: range) == range else { return whole }
        let maskChanges = previous.symmetricDifference(hidden)
        if let first = maskChanges.first, let last = maskChanges.last,
           first < range.location || last >= NSMaxRange(range) { return whole }
        return range
    }

    private func paint(_ parsed: LiveMarkdown?, in view: MarkdownTextView) {
        guard let storage = view.textStorage, !rendering else { return }
        rendering = true
        defer { rendering = false }
        plan = parsed
        let panels = parsed?.codeBlocks ?? []
        var panel = panels.startIndex
        blocks = parsed?.lines.filter {
            switch $0.block {
            case .bullet, .task, .quote, .rule: return $0.range.length > .zero
            case .code, .fence:
                while panel < panels.endIndex && NSMaxRange(panels[panel].range) <= $0.range.location {
                    panel += 1
                }
                return $0.range.length > .zero &&
                    (panel == panels.endIndex || panels[panel].range.location > $0.range.location)
            default: return false
            }
        } ?? []
        appliedSelection = decoratedSelection(in: view)
        let previous = hidden
        hidden = markers(in: view)
        formulas.removeAll(keepingCapacity: true)
        let style = LiveWritingStyle(theme: view.theme, live: parsed != nil)
        folded = collapsedLines(in: view)
        let eligible = canStyleLines(in: view, length: storage.length)
        if !eligible { lineLocal = false }
        let range = paintRange(in: storage, previous: previous)
        styledRange = range
        dirty = nil
        lineLocal = eligible
        // Only attribute edits. No replaceCharacters, didChangeText or undo
        // registration here. A native edit remains a single undo operation.
        storage.beginEditing()
        storage.setAttributes(style.body, range: range)
        if let parsed {
            for line in parsed.lines where line.range.length > .zero && NSLocationInRange(line.range.location, range) {
                style.apply(line, to: storage)
                if line.block == .rule {
                    // Keep a blank glyph on the line. An entirely null run is
                    // associated with the preceding newline by TextKit.
                    let first = line.range.location
                    formulas[first] = FormulaGlyph(opening: first, glyph: FormulaGlyph.blank)
                }
                for span in line.spans where span.style == .formula {
                    FormulaGlyph.collect(span, in: storage.string as NSString, into: &formulas)
                }
            }
            for block in panels { CodeSyntax.apply(block.tokens, to: storage, palette: view.theme.palette) }
            for spacer in parsed.spacers where NSLocationInRange(spacer.range.location, range) &&
                folded.contains(spacer.range.location) { spacer.collapse(in: storage) }
        }
        grids = visibleGrids(in: view)
        for grid in grids { grid.arrange(in: storage) }
        pictures = visiblePictures(in: view)
        for picture in pictures { picture.arrange(in: storage) }
        storage.endEditing()
        view.typingAttributes = style.body
        (view.enclosingScrollView as? MarkdownScrollView)?.scheduleRestore()
        // Attribute edits already invalidate layout. Requesting display for
        // the whole resizable view would synchronously typeset offscreen lines.
        view.setNeedsDisplay(view.visibleRect, avoidAdditionalLayout: true)
        if live && parsed == nil { MarkdownLayout.log.error("Kept literal Markdown after layout validation failed") }
    }

    // Search and multiple selections both expose the complete source.
    private func decoratedSelection(in view: MarkdownTextView) -> NSRange? {
        guard !showingSource, view.selectedRanges.count == Metrics.singleSelection else { return nil }
        return view.selectedRange()
    }

    private func markers(in view: MarkdownTextView) -> IndexSet {
        var result = IndexSet()
        guard let plan, let selection = decoratedSelection(in: view) else { return result }
        let text = view.string as NSString
        func isLineBreak(_ unit: unichar) -> Bool {
            UnicodeScalar(unit).map(CharacterSet.newlines.contains) == true
        }
        func touches(_ range: NSRange) -> Bool {
            if selection.length > .zero { return NSIntersectionRange(selection, range).length > .zero }
            return selection.location > range.location && selection.location < NSMaxRange(range)
        }
        for line in plan.lines {
            if line.block == .rule, !touches(line.range) {
                for index in line.range.location..<NSMaxRange(line.range) where !isLineBreak(text.character(at: index)) {
                    result.insert(index)
                }
            }
            if let prefix = line.prefix, line.block != .ordered,
               NSMaxRange(prefix) < NSMaxRange(line.range), !touches(prefix),
               !isLineBreak(text.character(at: NSMaxRange(prefix))) {
                result.insert(integersIn: prefix.location..<NSMaxRange(prefix))
            }
            for span in line.spans where !touches(span.range) || selection == span.content {
                result.insert(integersIn: span.range.location..<span.content.location)
                result.insert(integersIn: NSMaxRange(span.content)..<NSMaxRange(span.range))
            }
        }
        return result
    }

    private func visiblePictures(in view: MarkdownTextView) -> [MarkdownPicture] {
        guard let plan, !view.pictures.images.isEmpty, let selection = decoratedSelection(in: view) else { return [] }
        let text = view.string as NSString
        return plan.lines.compactMap { line in
            guard line.block == .body,
                  let picture = MarkdownPicture(range: line.range, text: text, pictures: view.pictures),
                  !picture.intersects(selection) else { return nil }
            return picture
        }
    }

    private func visibleGrids(in view: MarkdownTextView) -> [MarkdownGrid] {
        guard let plan, let selection = decoratedSelection(in: view) else { return [] }
        return plan.tables.compactMap { table in
            let grid = MarkdownGrid(table)
            return grid.intersects(selection) ? nil : grid
        }
    }

    private func collapsedLines(in view: MarkdownTextView) -> Set<Int> {
        guard let plan, let selection = decoratedSelection(in: view) else { return [] }
        return Set(plan.spacers.lazy.filter { $0.folded(for: selection) }.map { $0.range.location })
    }

    private func revealLines(in view: MarkdownTextView) {
        guard let plan, !plan.spacers.isEmpty, let storage = view.textStorage else { return }
        let next = collapsedLines(in: view)
        guard next != folded else { return }
        let changed = folded.symmetricDifference(next)
        rendering = true
        defer { rendering = false }
        let style = LiveWritingStyle(theme: view.theme, live: true)
        storage.beginEditing()
        for spacer in plan.spacers where changed.contains(spacer.range.location) {
            if next.contains(spacer.range.location) { spacer.collapse(in: storage) }
            else {
                storage.setAttributes(style.body, range: spacer.range)
                if spacer.kind != .blank {
                    style.apply(.init(range: spacer.range, prefix: nil, block: .fence, spans: []), to: storage)
                }
            }
        }
        folded = next
        storage.endEditing()
        view.typingAttributes = style.body
        view.setNeedsDisplay(view.visibleRect, avoidAdditionalLayout: true)
    }

    private func revealTables(in view: MarkdownTextView) {
        guard let plan, !plan.tables.isEmpty, let storage = view.textStorage else { return }
        let next = visibleGrids(in: view)
        let oldRanges = Set(grids.map(\.range)), nextRanges = Set(next.map(\.range))
        guard oldRanges != nextRanges else { return }
        rendering = true
        defer { rendering = false }
        let style = LiveWritingStyle(theme: view.theme, live: true)
        storage.beginEditing()
        for grid in grids where !nextRanges.contains(grid.range) {
            storage.setAttributes(style.body, range: storage.mutableString.lineRange(for: grid.range))
        }
        for grid in next where !oldRanges.contains(grid.range) { grid.arrange(in: storage) }
        grids = next
        storage.endEditing()
        view.typingAttributes = style.body
        view.setNeedsDisplay(view.visibleRect, avoidAdditionalLayout: true)
    }

    func reveal(in view: MarkdownTextView) {
        guard !rendering, plan != nil, !view.hasMarkedText(), !view.updatingMark else { return }
        let selection = decoratedSelection(in: view)
        guard selection != appliedSelection, source?.utf8.elementsEqual(view.string.utf8) == true else { return }
        appliedSelection = selection
        revealLines(in: view)
        if let plan, (!pictures.isEmpty || !view.pictures.images.isEmpty),
           visiblePictures(in: view).map(\.range) != pictures.map(\.range) {
            paint(plan, in: view)
            return
        }
        revealTables(in: view)
        let next = markers(in: view)
        if next == hidden { return }
        let difference = hidden.symmetricDifference(next)
        hidden = next
        if let first = difference.first, let last = difference.last {
            view.layoutManager?.invalidateGlyphs(forCharacterRange: NSRange(first...last), changeInLength: .zero,
                                                actualCharacterRange: nil)
        }
        view.setNeedsDisplay(view.visibleRect, avoidAdditionalLayout: true)
    }

    func layoutManager(_ manager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                       characterIndexes indexes: UnsafePointer<Int>, font: NSFont,
                       forGlyphRange range: NSRange) -> Int {
        guard !hidden.isEmpty, range.length > .zero else { return .zero }
        var values = Array(UnsafeBufferPointer(start: props, count: range.length))
        var displayed = Array(UnsafeBufferPointer(start: glyphs, count: range.length))
        for index in values.indices {
            let position = indexes[index]
            if let symbol = formulas[position], hidden.contains(symbol.opening) {
                if let glyph = symbol.glyph { displayed[index] = glyph }
                else { values[index].insert(.null) }
            } else if hidden.contains(position) { values[index].insert(.null) }
        }
        manager.setGlyphs(&displayed, properties: &values, characterIndexes: indexes, font: font, forGlyphRange: range)
        return range.length
    }

    // The same TextKit geometry drives both painting and hit testing. Never
    // infer a task's identity from its label or an old screen coordinate.
    func decorations(in view: MarkdownTextView, rect: NSRect, hit: NSPoint? = nil) -> NSRange? {
        guard !blocks.isEmpty || plan?.codeBlocks.isEmpty == false, let manager = view.layoutManager, let container = view.textContainer,
              container.size.width > .zero, !rendering else { return nil }
        if hit != nil {
            guard plan != nil, !view.updatingMark, !view.hasMarkedText(),
                  source?.utf8.elementsEqual(view.string.utf8) == true else { return nil }
        }
        let origin = view.textContainerOrigin
        let local = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: local, in: container)
        let visible = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        if hit == nil, let plan {
            for block in plan.codeBlocks {
                if block.range.location >= NSMaxRange(visible) { break }
                block.draw(in: view, visible: visible, folded: folded)
            }
        }
        let palette = view.theme.palette
        let accent = palette?.accent ?? NSColor.controlAccentColor
        for line in blocks {
            if line.range.location >= NSMaxRange(visible) { break }
            guard NSMaxRange(line.range) <= manager.textStorage?.length ?? .zero,
                  NSIntersectionRange(visible, line.range).length > .zero else { continue }
            // Leading null glyphs can be attached to the previous line's
            // newline by TextKit. Anchor at the first rendered character.
            var anchor = line.prefix?.location ?? line.range.location
            if line.block == .rule {
                guard hit == nil, hidden.contains(anchor) else { continue }
                let glyph = manager.glyphIndexForCharacter(at: anchor)
                let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let inset = container.lineFragmentPadding
                (palette?.secondary ?? NSColor.separatorColor).setFill()
                NSRect(x: origin.x + inset, y: origin.y + fragment.midY,
                       width: max(.zero, fragment.width - inset * 2), height: Metrics.edge).fill()
                continue
            }
            while anchor < NSMaxRange(line.range), hidden.contains(anchor) { anchor += 1 }
            guard anchor < NSMaxRange(line.range) else { continue }
            switch line.block {
            case .code, .fence, .quote:
                guard hit == nil else { continue }
                let start = manager.glyphIndexForCharacter(at: anchor)
                let end = manager.glyphIndexForCharacter(at: NSMaxRange(line.range) - 1)
                let top = manager.lineFragmentRect(forGlyphAt: start, effectiveRange: nil).minY
                let bottom = manager.lineFragmentRect(forGlyphAt: end, effectiveRange: nil).maxY
                let band = NSRect(x: origin.x, y: top + origin.y, width: container.size.width, height: bottom - top)
                if line.block == .quote {
                    (palette?.quoteBackground ?? accent.withAlphaComponent(Metrics.quoteOpacity)).setFill()
                    band.fill()
                    (palette?.quoteRule ?? accent).setFill()
                    NSRect(x: band.minX, y: band.minY, width: DocumentMetrics.stripe, height: band.height).fill()
                } else {
                    (palette?.codeBackground ?? NSColor.systemGray.withAlphaComponent(Metrics.codeOpacity)).setFill()
                    band.fill()
                }
            case .task, .bullet:
                guard let prefix = line.prefix, hidden.contains(prefix.location) else { continue }
                let index = manager.glyphIndexForCharacter(at: anchor)
                let fragment = manager.lineFragmentRect(forGlyphAt: index, effectiveRange: nil)
                let baseline = manager.location(forGlyphAt: index)
                let edge = Metrics.markerSize
                let box = NSRect(x: origin.x + fragment.minX + baseline.x - edge - Metrics.markerGap,
                                 y: origin.y + fragment.minY + baseline.y - edge + Metrics.hitSlop,
                                 width: edge, height: edge)
                if case let .task(done) = line.block {
                    if let hit {
                        if box.insetBy(dx: -Metrics.hitSlop, dy: -Metrics.hitSlop).contains(hit) { return prefix }
                    } else {
                        drawTask(box, done: done, color: accent)
                    }
                } else if hit == nil {
                    let inset = (edge - Metrics.bulletSize) / 2
                    accent.setFill()
                    NSBezierPath(ovalIn: box.insetBy(dx: inset, dy: inset)).fill()
                }
            default: break
            }
        }
        return nil
    }

    private func drawTask(_ rect: NSRect, done: Bool, color: NSColor) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: Metrics.checkRadius, yRadius: Metrics.checkRadius)
        if done {
            color.setFill()
            shape.fill()
            let mark = NSImage(systemSymbolName: Metrics.checkSymbol, accessibilityDescription: nil)
            let config = NSImage.SymbolConfiguration(paletteColors: [.white])
            mark?.withSymbolConfiguration(config)?.draw(in: rect.insetBy(dx: Metrics.edge, dy: Metrics.edge))
        } else {
            color.setStroke()
            shape.lineWidth = Metrics.edge
            shape.stroke()
        }
    }
}

@MainActor private struct LiveWritingStyle {
    private typealias Metrics = LiveWritingMetrics
    private typealias Attributes = [NSAttributedString.Key: Any]
    private let palette: DocumentPalette?
    let body: [NSAttributedString.Key: Any]
    private let regular: NSFont
    private let code: NSFont
    private let secondary: NSColor

    init(theme: DocumentTheme, live: Bool) {
        palette = theme.palette
        let size = WritingLayout.pointSize
        let font = NSFont.systemFont(ofSize: size)
        regular = live ? palette?.font(size: size, strong: false, serif: false) ?? font : font
        code = .monospacedSystemFont(ofSize: Metrics.codeSize, weight: .regular)
        secondary = palette?.secondary ?? .secondaryLabelColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = MarkdownLayout.lineGap
        if live { paragraph.paragraphSpacing = Metrics.paragraphGap }
        body = [.font: regular, .foregroundColor: palette?.body ?? NSColor.labelColor, .paragraphStyle: paragraph]
    }

    func apply(_ line: LiveMarkdown.Line, to storage: NSTextStorage) {
        guard line.block != .body || !line.spans.isEmpty else { return }
        var font = regular
        var attributes = Attributes()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = MarkdownLayout.lineGap
        paragraph.paragraphSpacing = Metrics.paragraphGap
        switch line.block {
        case .heading(let level):
            let index = level - DocumentMetrics.firstHeading
            let size = Metrics.headingSizes.indices.contains(index) ? Metrics.headingSizes[index] : regular.pointSize
            font = palette?.headingFont(size: regular.pointSize, depth: level, serif: false)
                ?? .systemFont(ofSize: size, weight: .bold)
            attributes[.font] = font
            attributes[.foregroundColor] = palette?.heading ?? NSColor.labelColor
            if line.range.location > .zero { paragraph.paragraphSpacingBefore = Metrics.headingGap }
            paragraph.paragraphSpacing = Metrics.headingAfter
            paragraph.lineSpacing = .zero
        case .quote:
            attributes[.foregroundColor] = palette?.quote ?? NSColor.secondaryLabelColor
            paragraph.headIndent = DocumentMetrics.inset
            paragraph.firstLineHeadIndent = paragraph.headIndent
        case .code, .fence:
            paragraph.headIndent = CodeSurface.horizontal
            paragraph.firstLineHeadIndent = paragraph.headIndent
            paragraph.tailIndent = -CodeSurface.horizontal
            paragraph.lineSpacing = CodeSurface.spacing
            paragraph.paragraphSpacing = .zero
            attributes[.font] = code
            attributes[.foregroundColor] = palette?.code ?? NSColor.labelColor
        case .task, .bullet, .ordered:
            paragraph.headIndent = Metrics.indent
            if line.block != .ordered { paragraph.firstLineHeadIndent = paragraph.headIndent }
            paragraph.paragraphSpacing = Metrics.listGap
            if line.block == .task(true) {
                attributes[.foregroundColor] = secondary
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
        case .rule: attributes[.font] = FormulaGlyph.font
        case .body: break
        }
        if line.block != .body {
            attributes[.paragraphStyle] = paragraph
            storage.addAttributes(attributes, range: line.range)
        }
        if let prefix = line.prefix {
            storage.addAttribute(.foregroundColor, value: secondary, range: prefix)
        }
        for span in line.spans {
            storage.addAttribute(.foregroundColor, value: secondary,
                                 range: NSRange(span.range.location..<span.content.location))
            storage.addAttribute(.foregroundColor, value: secondary,
                                 range: NSRange(NSMaxRange(span.content)..<NSMaxRange(span.range)))
            let ink: Attributes
            switch span.style {
            case .highlight:
                ink = [.backgroundColor: NSColor.systemYellow.withAlphaComponent(Metrics.highlightOpacity)]
            case .formula:
                storage.addAttributes([.font: FormulaGlyph.font, .ligature: 0,
                    .foregroundColor: palette?.emphasis ?? NSColor.labelColor], range: span.range)
                continue
            case .bold:
                let strong = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                ink = [.font: strong, .foregroundColor: palette?.emphasis ?? NSColor.labelColor]
            case .italic: ink = [.obliqueness: Metrics.obliqueness]
            case .strike: ink = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
            case .link:
                ink = [.foregroundColor: palette?.link ?? NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
            case .code:
                ink = [.font: code, .foregroundColor: palette?.inlineCode ?? NSColor.systemPurple,
                       .backgroundColor: palette?.inlineBackground ?? NSColor.systemGray.withAlphaComponent(Metrics.codeOpacity)]
            }
            storage.addAttributes(ink, range: span.content)
        }
    }
}
