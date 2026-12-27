import Foundation
import IsleCore

/// Display excerpts only. Status, dates and totals come from the full snapshot.
enum DossierInsightsEvidence {
    static let excerptPrefix = "（节选）"
    static let ellipsis = "…"

    private enum Rule {
        static let field = "项目档案摘录", unknownDate = "日期未知"
        static let maxInput = max(PlanPolicy.maxTitle, PlanPolicy.maxFacet, MeetingPolicy.fieldLimit, Policy.maxName)
        // Check destinations rather than single slashes, tags or filename extensions.
        static let unsafe = try? NSRegularExpression(pattern: [
            #"://|www\.|(?<![a-z])(?:file|mailto|javascript|data|tel):\S"#,
            #"\]\s*\(|\[\[|\]\[|[a-z0-9._%+-]@[\w.-]+\."#,
            #"(?<![\p{L}\p{N}])[/\\]\S|[/\\]\p{L}[^\s/\\]*[/\\]|%(?:2f|5c)"#,
            #"(?:token|authorization|api[_ -]?key|password|secret|密钥|令牌|密码|口令)\s*[:=]|bearer\s+\S+"#
        ].joined(separator: "|"), options: .caseInsensitive)
    }

    static func excerpt(_ value: String, limit: Int) -> String? {
        guard limit > .zero, !value.isEmpty,
              (try? PlanPolicy.checkInput(value, Rule.field, limit: Rule.maxInput)) != nil,
              !value.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
        else { return nil }

        // Inspect the full field before truncating. Keep the source spelling for display.
        let text = value.clean
        let probe = text.precomposedStringWithCompatibilityMapping
        guard !text.hasPrefix(excerptPrefix), probe.rangeOfCharacter(from: .illegalCharacters) == nil,
              let unsafe = Rule.unsafe,
              unsafe.firstMatch(in: probe, range: NSRange(probe.startIndex..., in: probe)) == nil
        else { return nil }

        let cut = text.count > limit
        let available = cut ? limit - excerptPrefix.count - ellipsis.count : limit
        guard available > .zero else { return nil }
        let excerpt = String(text.prefix(available)).clean
        guard excerpt.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return cut ? excerptPrefix + excerpt + ellipsis : excerpt
    }

    static func day(_ date: Date) -> String {
        guard (try? PlanPolicy.validateDate(date)) != nil else { return Rule.unknownDate }
        return PlanReport.Format.date(date)
    }
}
