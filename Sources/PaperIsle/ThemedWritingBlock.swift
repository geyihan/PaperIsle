import AppKit
import SwiftUI

/// Themes decorate the same inert Markdown that the standard preview displays.
struct ThemedWritingBlock: View {
    let block: Paragraph
    let palette: DocumentPalette
    let serif: Bool
    private typealias Metrics = DocumentMetrics
    private static let points = WritingLayout.pointSize

    static func inline(_ paragraph: Paragraph, palette: DocumentPalette) -> AttributedString {
        var text = paragraph.writingText
        guard paragraph.role == .body else { return text }
        for run in text.runs {
            guard let intent = run.foundation.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                text[run.range].swiftUI.foregroundColor = Color(nsColor: palette.inlineCode)
                text[run.range].swiftUI.backgroundColor = Color(nsColor: palette.inlineBackground)
            } else if intent.contains(.stronglyEmphasized) || intent.contains(.emphasized) {
                text[run.range].swiftUI.foregroundColor = Color(nsColor: palette.emphasis)
            }
        }
        return text
    }

    var body: some View {
        content
            .font(Font(palette.font(size: Self.points, strong: false, serif: serif) as CTFont))
            .lineSpacing(Self.points * palette.lineFactor)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        switch block.role {
        case .heading:
            heading
        case .code:
            WritingCodePreview(block: block, palette: palette)
        case .body:
            if let quote = block.blockQuote {
                Text(Self.inline(quote, palette: palette))
                    .foregroundStyle(Color(nsColor: palette.quote))
                    .padding(Metrics.inset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: palette.quoteBackground))
                    .overlay(alignment: .leading) {
                        if let rule = palette.quoteRule { Color(nsColor: rule).frame(width: Metrics.stripe) }
                    }
            } else {
                Text(Self.inline(block, palette: palette)).foregroundStyle(Color(nsColor: palette.body))
            }
        }
    }

    @ViewBuilder private var heading: some View {
        let decoration = palette.decoration(block.level)
        let centered = palette.centersHeading(block.level)
        let font = palette.headingFont(size: Self.points, depth: block.level, serif: serif)
        let title = Text(Self.inline(block, palette: palette))
            .font(Font(font as CTFont))
            .multilineTextAlignment(centered ? .center : .leading)
            .foregroundStyle(decoration == .banner ? Color.white : Color(nsColor: palette.heading))
        let rule = Color(nsColor: palette.rule)
        switch decoration {
        case .none:
            title.frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        case .underline:
            title.padding(.bottom, Metrics.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) { rule.frame(height: Metrics.rule) }
        case .shortRule:
            title.padding(.bottom, Metrics.gap + Metrics.shortHeight)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
                .overlay(alignment: centered ? .bottom : .bottomLeading) {
                    Capsule().fill(gradient).frame(width: Metrics.shortWidth, height: Metrics.shortHeight)
                }
        case .stripe:
            title.padding(.leading, Metrics.inset)
                .overlay(alignment: .leading) { rule.frame(width: Metrics.stripe) }
        case .banner:
            title.padding(.horizontal, Metrics.inset).padding(.vertical, Metrics.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(gradient, in: RoundedRectangle(cornerRadius: Metrics.radius))
        }
    }

    private var gradient: LinearGradient {
        LinearGradient(colors: palette.gradient.map { Color(nsColor: $0) }, startPoint: .leading, endPoint: .trailing)
    }
}

extension Paragraph {
    /// Keep the reader's indexed text and clipping coordinates independent
    /// from the editor preview. Only display markup that the editor recognizes.
    var writingText: AttributedString {
        guard role != .code, text.contains(MarkdownFormat.formula.rawValue)
                || text.contains(MarkdownFormat.highlight.rawValue) else { return styled }
        var result = AttributedString()
        var specialized = false
        HTMLText.runs(text) { value, style in
            var run = AttributedString(value)
            switch style {
            case .highlight:
                run.swiftUI.backgroundColor = Color(nsColor: .systemYellow).opacity(LiveWritingMetrics.highlightOpacity)
                specialized = true
            case .formula:
                run.foundation.inlinePresentationIntent = .emphasized
                specialized = true
            case .code: run.foundation.inlinePresentationIntent = .code
            case .strike: run.foundation.inlinePresentationIntent = .strikethrough
            case .bold: run.foundation.inlinePresentationIntent = .stronglyEmphasized
            case .italic: run.foundation.inlinePresentationIntent = .emphasized
            case .link, .none: break
            }
            result.append(run)
        }
        return specialized ? result : styled
    }
}

struct WritingCodePreview: View {
    let block: Paragraph
    let palette: DocumentPalette?

    private var attributed: AttributedString {
        let text = NSMutableAttributedString(string: block.text)
        let range = NSRange(location: .zero, length: text.length)
        CodeSyntax.apply(CodeSyntax.tokens(in: text.mutableString, range: range, language: block.language),
                         to: text, palette: palette)
        return (try? AttributedString(text, including: \.appKit)) ?? AttributedString(block.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DocumentMetrics.gap) {
            if let language = block.language {
                Text(verbatim: language).font(.system(size: CodeSurface.labelSize, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: palette?.secondary ?? .secondaryLabelColor))
            }
            Text(attributed).font(.system(size: LiveWritingMetrics.codeSize, design: .monospaced))
                .lineSpacing(CodeSurface.spacing)
                .foregroundStyle(Color(nsColor: palette?.code ?? .labelColor))
        }
        .padding(.horizontal, CodeSurface.horizontal)
        .padding(.vertical, CodeSurface.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: CodeSurface.background(palette)), in: RoundedRectangle(cornerRadius: DocumentMetrics.radius))
    }
}
