import AppKit

/// Stored independently of the window style. A nil palette preserves the
/// existing dynamic ink, typographic scale and system appearance.
enum DocumentTheme: String, Codable, CaseIterable, Sendable {
    case standard, oneLight, oneDark, mdmdtLight, mdmdtDark, cherry

    static let label = "文档主题"

    var title: String {
        switch self {
        case .standard: "跟随界面"
        case .oneLight: "OneLight 浅色"
        case .oneDark: "OneLight 深色"
        case .mdmdtLight: "Mdmdt 浅色"
        case .mdmdtDark: "Mdmdt 深色"
        case .cherry: "Phycat Cherry"
        }
    }

    var palette: DocumentPalette? {
        switch self {
        case .standard: nil
        case .oneLight: .oneLight
        case .oneDark: .oneDark
        case .mdmdtLight: .mdmdtLight
        case .mdmdtDark: .mdmdtDark
        case .cherry: .cherry
        }
    }
}

enum DocumentDecoration: Equatable {
    case none, underline, stripe, shortRule, banner
}

struct DocumentPalette {
    private struct Typography {
        let levels: [CGFloat]
        let decorations: [Int: DocumentDecoration]
        let lineFactor: CGFloat
        let faces: [String]
        var darkFaces: [String]?
        var lightMonospacedHeading: String?
        var centeredDepth: Int?

        static let one = Self(
            levels: [2.5, 1.7, 1.5, 1.25, 1.15, 1], decorations: [2: .underline, 3: .stripe],
            lineFactor: 0.35, faces: ["Cascadia Code"], lightMonospacedHeading: "CascadiaCode-Light", centeredDepth: 1
        )
        static let mdmdt = Self(
            levels: [2, 1.75, 1.5, 1.25, 1.125, 1], decorations: [1: .underline],
            lineFactor: 0.35, faces: ["LXGW WenKai GB Screen", "PingFang SC"], darkFaces: ["PingFang SC"]
        )
        static let cherry = Self(
            levels: [1.8, 1.4, 1.3, 1.15, 1.1, 1.1], decorations: [1: .shortRule, 2: .banner, 3: .stripe],
            lineFactor: 0.45, faces: ["Optima", "LXGW WenKai", "PingFang SC"], centeredDepth: 1
        )
        static let serifFace = "Songti SC"
        static let baseSizes: ClosedRange<CGFloat> = 1...128
    }

    private let typography: Typography
    let isDark: Bool
    let canvas, body, secondary, heading, accent, link: NSColor
    let quote, quoteBackground, code, codeBackground, inlineCode, inlineBackground: NSColor
    let emphasis, selection, selectionText, rule: NSColor
    let quoteRule: NSColor?
    let gradient: [NSColor]

    var lineFactor: CGFloat { typography.lineFactor }

    func headingScale(_ depth: Int) -> CGFloat {
        guard depth > .zero, depth <= typography.levels.count else { return 1 }
        return typography.levels[depth - 1]
    }

    func decoration(_ depth: Int) -> DocumentDecoration {
        typography.decorations[depth] ?? .none
    }

    func centersHeading(_ depth: Int) -> Bool {
        typography.centeredDepth == depth
    }

    func font(size: CGFloat, strong: Bool, serif: Bool) -> NSFont {
        face(size: baseSize(size), strong: strong, serif: serif)
    }

    func headingFont(size: CGFloat, depth: Int, serif: Bool) -> NSFont {
        let points = baseSize(size) * headingScale(depth)
        if !serif, let light = typography.lightMonospacedHeading {
            return NSFont(name: light, size: points) ?? .monospacedSystemFont(ofSize: points, weight: .light)
        }
        return face(size: points, strong: true, serif: serif)
    }

    private func baseSize(_ size: CGFloat) -> CGFloat {
        size.isFinite && Typography.baseSizes.contains(size) ? size : CGFloat(ReadingSize.regular.rawValue)
    }

    private func face(size: CGFloat, strong: Bool, serif: Bool) -> NSFont {
        let preferred = isDark ? typography.darkFaces ?? typography.faces : typography.faces
        let candidates = serif ? [Typography.serifFace] : preferred
        for name in candidates {
            guard let font = NSFont(name: name, size: size) else { continue }
            return strong ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
        }
        let weight: NSFont.Weight = strong ? .semibold : .regular
        if typography.lightMonospacedHeading != nil && !serif {
            return .monospacedSystemFont(ofSize: size, weight: weight)
        }
        return .systemFont(ofSize: size, weight: weight)
    }

    private static func rgb(_ value: UInt32) -> NSColor {
        func channel(_ bits: UInt32) -> CGFloat {
            CGFloat(UInt8(truncatingIfNeeded: bits)) / CGFloat(UInt8.max)
        }
        return NSColor(srgbRed: channel(value >> 16), green: channel(value >> 8), blue: channel(value), alpha: 1)
    }

    // Native, opaque sRGB colors. Keep the source hues for decoration, with
    // separate text colors for readable links, inline code and banner labels.
    private static let oneRule = rgb(0x166FF3), oneAccent = rgb(0x105DC5)
    private static let oneDarkRule = rgb(0x1259C2), oneDarkAccent = rgb(0x78ADFF)
    private static let oneSelection = rgb(0x3266D0), white = rgb(0xFFFFFF)
    fileprivate static let oneLight = Self(
        typography: .one, isDark: false,
        canvas: rgb(0xF2F2F2), body: rgb(0x000000), secondary: rgb(0x5C6270), heading: rgb(0x000000),
        accent: oneAccent, link: rgb(0xA227C2), quote: rgb(0x262626), quoteBackground: rgb(0xE4ECFC),
        code: rgb(0xB2B2B2), codeBackground: rgb(0x282C34), inlineCode: rgb(0xBA321F), inlineBackground: rgb(0xE6E7E9),
        emphasis: oneAccent, selection: oneSelection, selectionText: white, rule: oneRule, quoteRule: oneRule, gradient: []
    )
    fileprivate static let oneDark = Self(
        typography: .one, isDark: true,
        canvas: rgb(0x282C34), body: rgb(0xC3C3C3), secondary: rgb(0xA9ADB6), heading: rgb(0xC3C3C3),
        accent: oneDarkAccent, link: rgb(0xE682FF), quote: rgb(0xC3C3C3), quoteBackground: rgb(0x353A45),
        code: rgb(0xC3C3C3), codeBackground: rgb(0x3A3F4A), inlineCode: rgb(0xFF9283), inlineBackground: rgb(0x3A3F4A),
        emphasis: oneDarkAccent, selection: oneSelection, selectionText: white, rule: oneDarkRule,
        quoteRule: oneDarkRule, gradient: []
    )

    // Mdmdt by cayxc. The quote and inline tints are precomposed on each page.
    private static let mdmdtRule = rgb(0x3E69D7)
    fileprivate static let mdmdtLight = Self(
        typography: .mdmdt, isDark: false,
        canvas: rgb(0xFAFAFA), body: rgb(0x000000), secondary: rgb(0x666666), heading: rgb(0x0B1015),
        accent: mdmdtRule, link: rgb(0x355FCE), quote: rgb(0x0B1015), quoteBackground: rgb(0xEFF1F8),
        code: rgb(0x2F479F), codeBackground: rgb(0xEDEDEF), inlineCode: rgb(0x2F479F), inlineBackground: rgb(0xDEE4F5),
        emphasis: rgb(0x0B1015), selection: rgb(0xF9DBB0), selectionText: rgb(0x000000), rule: rgb(0xD3D3D3),
        quoteRule: mdmdtRule, gradient: []
    )
    fileprivate static let mdmdtDark = Self(
        typography: .mdmdt, isDark: true,
        canvas: rgb(0x1B1B1F), body: rgb(0xD0D0D0), secondary: rgb(0xA1A1AC), heading: rgb(0xD0D0D0),
        accent: rgb(0x90B0FF), link: rgb(0x90B0FF), quote: rgb(0xD0D0D0), quoteBackground: rgb(0x1F2435),
        code: rgb(0xBBC7FD), codeBackground: rgb(0x282A32), inlineCode: rgb(0xBBC7FD), inlineBackground: rgb(0x263257),
        emphasis: rgb(0xD0D0D0), selection: rgb(0x725315), selectionText: white, rule: rgb(0x3C3E46),
        quoteRule: mdmdtRule, gradient: []
    )

    private static let cherryRule = rgb(0xAA1141), cherryRed = rgb(0xB41919)
    fileprivate static let cherry = Self(
        typography: .cherry, isDark: false,
        canvas: white, body: rgb(0x333333), secondary: rgb(0x666666), heading: rgb(0x222222),
        accent: cherryRule, link: rgb(0x9A0036), quote: rgb(0x555555), quoteBackground: rgb(0xFFF6F6),
        code: rgb(0x333333), codeBackground: rgb(0xF8F8F8), inlineCode: rgb(0x9A0000), inlineBackground: rgb(0xF4EAEA),
        emphasis: rgb(0xAA1111), selection: rgb(0xFFC5C5), selectionText: rgb(0x333333), rule: cherryRule,
        quoteRule: nil, gradient: [cherryRed, rgb(0xC73D87), cherryRed]
    )
}

/// Both native text views keep their system selection attributes when the
/// fixed palette is cleared. No appearance changes escape the scroll view.
@MainActor
struct DocumentCanvas {
    private let selection: [NSAttributedString.Key: Any]

    init(_ text: NSTextView) {
        selection = text.selectedTextAttributes
    }

    func apply(_ colors: DocumentPalette?, to text: NSTextView) {
        let scroll = text.enclosingScrollView
        scroll?.appearance = colors.flatMap { NSAppearance(named: $0.isDark ? .darkAqua : .aqua) }
        scroll?.backgroundColor = colors?.canvas ?? .textBackgroundColor
        scroll?.drawsBackground = colors != nil
        var attributes = selection
        if let colors {
            attributes[.backgroundColor] = colors.selection
            attributes[.foregroundColor] = colors.selectionText
        }
        text.selectedTextAttributes = attributes
    }
}
