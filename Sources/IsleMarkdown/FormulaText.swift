import Foundation

/// Local, bounded math notation. Unrecognized TeX stays literal. In particular
/// no macro expansion, file access, script, or external rendering service.
package enum FormulaText {
    private enum Syntax {
        static let limit = 1_024, nesting = 12
        static let commands = [
            "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε",
            "theta": "θ", "lambda": "λ", "mu": "μ", "pi": "π", "rho": "ρ", "sigma": "σ",
            "phi": "φ", "omega": "ω", "Delta": "Δ", "Sigma": "Σ", "Omega": "Ω",
            "times": "×", "cdot": "⋅", "pm": "±", "leq": "≤", "geq": "≥", "neq": "≠",
            "infty": "∞", "sum": "∑", "int": "∫", "rightarrow": "→", "to": "→",
            "approx": "≈", "partial": "∂", "div": "÷", "sin": "sin", "cos": "cos",
            "tan": "tan", "lim": "lim", "ln": "ln", "log": "log", "in": "∈"
        ]
        static let upper = Dictionary(uniqueKeysWithValues: zip("0123456789+-=()in", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁱⁿ"))
        static let lower = Dictionary(uniqueKeysWithValues: zip("0123456789+-=()aehijklmnoprstuvx", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ"))
        static let superscript: Character = "^", subscriptMark: Character = "_"
        static let open: Character = "{", close: Character = "}", escape: Character = "\\"
        static let fraction = "frac", root = "sqrt"
    }

    package static func render(_ body: String) -> String? {
        guard !body.isEmpty, body.utf16.count <= Syntax.limit, !body.contains(where: \.isNewline),
              !body.allSatisfy(\.isWhitespace) else { return nil }
        var reader = Reader(remaining: body[...])
        guard let result = reader.expression(depth: .zero), reader.remaining.isEmpty else { return nil }
        return result
    }

    private struct Reader {
        var remaining: Substring

        mutating func expression(depth: Int) -> String? {
            guard depth <= Syntax.nesting else { return nil }
            var output = ""
            while let next = remaining.first, next != Syntax.close {
                if next == Syntax.superscript || next == Syntax.subscriptMark {
                    remaining.removeFirst()
                    guard !output.isEmpty, let value = atom(depth: depth, grouped: false) else { return nil }
                    let map = next == Syntax.superscript ? Syntax.upper : Syntax.lower
                    let symbols = value.compactMap { map[$0] }
                    output += symbols.count == value.count ? String(symbols) : "\(next)(\(value))"
                } else {
                    guard let value = atom(depth: depth, grouped: true) else { return nil }
                    output += value
                }
            }
            return output.isEmpty || output.allSatisfy(\.isWhitespace) ? nil : output
        }

        mutating func group(depth: Int) -> String? {
            guard remaining.first == Syntax.open else { return nil }
            remaining.removeFirst()
            guard let value = expression(depth: depth + 1), remaining.first == Syntax.close else { return nil }
            remaining.removeFirst()
            return value
        }

        mutating func atom(depth: Int, grouped: Bool) -> String? {
            guard let next = remaining.first, next != Syntax.close,
                  next != Syntax.superscript, next != Syntax.subscriptMark else { return nil }
            if next == Syntax.open {
                guard let value = group(depth: depth) else { return nil }
                return grouped ? "(\(value))" : value
            }
            remaining.removeFirst()
            guard next == Syntax.escape else {
                return !grouped && next.isWhitespace ? nil : String(next)
            }
            let command = String(remaining.prefix { $0.isASCII && $0.isLetter })
            remaining.removeFirst(command.count)
            switch command {
            case Syntax.fraction:
                guard let numerator = group(depth: depth), let denominator = group(depth: depth) else { return nil }
                return "(\(numerator))/(\(denominator))"
            case Syntax.root:
                guard let inner = group(depth: depth) else { return nil }
                return "√(\(inner))"
            default: return Syntax.commands[command]
            }
        }
    }
}
