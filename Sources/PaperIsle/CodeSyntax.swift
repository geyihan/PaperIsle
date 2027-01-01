import AppKit

extension CodeSyntax {
    static func apply(_ tokens: [Token], to text: NSMutableAttributedString, palette: DocumentPalette?) {
        var colors = [Role: NSColor]()
        for token in tokens where NSMaxRange(token.range) <= text.length {
            let ink = colors[token.role] ?? token.role.ink(dark: palette?.isDark)
            colors[token.role] = ink
            text.addAttribute(.foregroundColor, value: ink, range: token.range)
        }
    }
}

private extension CodeSyntax.Role {
    /// The standard theme follows the view even when the appearance changes
    /// without a text edit. Fixed paper themes keep their own light/dark pair.
    func ink(dark: Bool?) -> NSColor {
        func color(_ hex: UInt32) -> NSColor {
            func channel(_ value: UInt32) -> CGFloat {
                CGFloat(UInt8(truncatingIfNeeded: value)) / CGFloat(UInt8.max)
            }
            return NSColor(srgbRed: channel(hex >> 16), green: channel(hex >> 8), blue: channel(hex), alpha: 1)
        }
        let pair: (light: UInt32, dark: UInt32)
        switch self {
        case .keyword: pair = (0x833094, 0xE6AEFF)
        case .string: pair = (0x176137, 0xA2DBAC)
        case .comment: pair = (0x5D6877, 0xB6BFCC)
        case .numeric: pair = (0x994317, 0xFFC496)
        case .command: pair = (0x1356AC, 0x93C7FF)
        case .variable: pair = (0x964058, 0xFFA7C3)
        }
        if let dark { return color(dark ? pair.dark : pair.light) }
        let light = color(pair.light), night = color(pair.dark)
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : light }
    }
}
