import Foundation
import IsleCore

/// Adapt a single Chinese clock to the existing inline grammar. Transform
/// just its hour so numerals in a task name are never interpreted as times.
enum QuickCaptureTask {
    private enum Rule {
        static let hourGroup = 1, single = 1
        static let clock = try? NSRegularExpression(
            pattern: #"(?:上午|中午|下午|晚上)(十[一二]?|[一二两三四五六七八九]|\d{1,2})[点时](?:半|(?:\d{1,2})分?)?|(?<![:\d])(?:[01]?\d|2[0-3]):[0-5]\d(?![:\d])"#)
        static let hours = ["一": "1", "二": "2", "两": "2", "三": "3", "四": "4", "五": "5", "六": "6",
                            "七": "7", "八": "8", "九": "9", "十": "10", "十一": "11", "十二": "12"]
    }

    static func suggestion(_ text: String, at reference: Date) -> NaturalDateMatch? {
        guard (try? QuickCaptureStore.validate(text, as: .task)) != nil,
              (try? PlanPolicy.validateDate(reference)) != nil, let pattern = Rule.clock else { return nil }
        let source = text as NSString
        let clocks = pattern.matches(in: text, range: NSRange(location: .zero, length: source.length))
        if clocks.count > Rule.single {
            return NaturalDateMatch(cleanedTitle: text.clean, plannedDay: nil, plannedClock: nil,
                                    estimatedMinutes: nil, ambiguous: true,
                                    matchedFragments: clocks.map { source.substring(with: $0.range) })
        }
        guard let clock = clocks.first,
              clock.range(at: Rule.hourGroup).location != NSNotFound,
              let hour = Range(clock.range(at: Rule.hourGroup), in: text),
              let digits = Rule.hours[String(text[hour])],
              let span = Range(clock.range, in: text) else {
            return NaturalDateParser.parse(text, referenceDate: reference)
        }
        let original = String(text[span])
        let numeric = String(text[span.lowerBound..<hour.lowerBound]) + digits + String(text[hour.upperBound..<span.upperBound])
        let normalized = text.replacingCharacters(in: span, with: numeric)
        guard let parsed = NaturalDateParser.parse(normalized, referenceDate: reference) else { return nil }
        if parsed.ambiguous {
            return NaturalDateMatch(cleanedTitle: text.clean, plannedDay: nil, plannedClock: nil,
                                    estimatedMinutes: nil, ambiguous: true, matchedFragments: parsed.matchedFragments)
        }
        guard parsed.plannedClock != nil, parsed.matchedFragments.contains(numeric) else { return nil }
        let title = parsed.cleanedTitle == normalized.clean ? text.clean : parsed.cleanedTitle
        return NaturalDateMatch(cleanedTitle: title, plannedDay: parsed.plannedDay, plannedClock: parsed.plannedClock,
                                estimatedMinutes: parsed.estimatedMinutes, ambiguous: false,
                                matchedFragments: parsed.matchedFragments.map { $0 == numeric ? original : $0 })
    }
}
