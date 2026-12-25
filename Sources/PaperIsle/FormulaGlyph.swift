import AppKit
import CoreText

/// A display-only map. Source offsets, selection, copy, undo and IME all stay
/// in the original string. Use literal text if substitution cannot fit safely.
@MainActor struct FormulaGlyph {
    // Use a single face with Greek and super/subscript coverage. Glyph IDs
    // belong to their font, so a per-character fallback cannot be substituted.
    static let font = NSFont(name: "LucidaGrande", size: WritingLayout.pointSize)
        ?? NSFont.systemFont(ofSize: WritingLayout.pointSize)
    static let blank: CGGlyph = {
        var space = UniChar(Unicode.Scalar(" ").value)
        var glyph = CGGlyph()
        CTFontGetGlyphsForCharacters(font, &space, &glyph, 1)
        return glyph
    }()
    let opening: Int
    let glyph: CGGlyph?

    static func collect(_ span: LiveMarkdown.Span, in source: NSString, into result: inout [Int: Self]) {
        let original = source.substring(with: span.content)
        guard original.utf8.allSatisfy({ $0 < 128 }),
              let value = FormulaText.render(original), value != original,
              value.utf16.count <= span.range.length else { return }
        let units = Array(value.utf16)
        var glyphs = [CGGlyph](repeating: .zero, count: units.count)
        guard !units.isEmpty, CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { return }
        for index in 0..<span.range.length {
            result[span.range.location + index] = Self(opening: span.range.location,
                glyph: glyphs.indices.contains(index) ? glyphs[index] : nil)
        }
    }
}
