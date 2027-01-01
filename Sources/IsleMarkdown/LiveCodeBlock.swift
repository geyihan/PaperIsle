import Foundation

/// Fences retain their source lines and remain hit-testable in TextKit.
/// An inactive line reserves just enough room for the inset or language.
package struct LiveCodeBlock: Sendable {
    package struct Spacer: Sendable {
        package enum Kind: Sendable { case edge, header, blank }
        package let range: NSRange
        package let kind: Kind

        package func folded(for selection: NSRange) -> Bool {
            if selection.length > .zero {
                return kind == .blank || NSIntersectionRange(range, selection).length == .zero
            }
            return !NSLocationInRange(selection.location, range)
        }
    }

    package let opening: NSRange
    package let closing: NSRange
    package let language: String?
    package let tokens: [CodeSyntax.Token]
    package var range: NSRange { NSRange(opening.location..<NSMaxRange(closing)) }
}
