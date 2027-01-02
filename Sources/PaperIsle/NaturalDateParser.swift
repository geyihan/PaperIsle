import Foundation

/// Deterministic, bounded O(n) pure-Swift date/clock/duration parser for inline task creation.
/// Never silently swallows text: callers display an opt-in confirmation capsule and ignore on ambiguity.
struct NaturalDateMatch: Equatable, Sendable {
    let cleanedTitle: String
    let plannedDay: Date?
    let plannedClock: PlanClock?
    let estimatedMinutes: Int?
    let ambiguous: Bool
    let matchedFragments: [String]

    var hasStructuredFields: Bool {
        !ambiguous && (plannedDay != nil || plannedClock != nil || estimatedMinutes != nil)
    }

    var requiresConfirmation: Bool {
        hasStructuredFields && matchedFragments.contains(where: NaturalDateParser.isHyphenNumericDate)
    }

    func summary(calendar: Calendar = PlanPolicy.calendar) -> String {
        var parts = [String]()
        if let plannedDay {
            let m = calendar.component(.month, from: plannedDay)
            let d = calendar.component(.day, from: plannedDay)
            let wd = PlanCalendarLayout.weekday(plannedDay)
            parts.append("\(m)/\(d)（\(wd)）")
        }
        if let plannedClock {
            parts.append(plannedClock.label)
        }
        if let estimatedMinutes {
            parts.append("预计 \(PlanTimeModel.formatMinutes(estimatedMinutes))")
        }
        return parts.joined(separator: " · ")
    }
}

enum NaturalDateParser {
    private enum Rule {
        static let hyphen = "-"
        static let underscore: Character = "_"
        static let numericDateRegex = try? NSRegularExpression(
            pattern: #"(?<![\d./-])(\d{1,2})([/-])(\d{1,2})(?![\d./-])"#
        )
        static let hyphenDateRegex = try? NSRegularExpression(pattern: #"\A\d{1,2}-\d{1,2}\z"#)
        static let numberedPrefixes = ["第", "编号", "序号", "章节", "小节", "习题", "例题"]
        static let numberedSuffixes = [
            "小节", "单元", "部分", "模块", "阶段", "讲义",
            "节", "讲", "章", "课", "集", "期", "页", "题", "条", "步", "项", "组",
            "篇", "卷", "册", "回", "幕", "段", "行", "列", "号", "版", "轮", "批",
            "次", "层", "季", "周", "天"
        ]
        static let englishNumberedPrefixes = [
            "chapter", "ch", "section", "sec", "unit", "module", "lesson",
            "part", "episode", "ep", "no", "page", "slide", "step", "item"
        ]
    }

    private static let weekdayMap: [Character: Int] = [
        "一": 2, "二": 3, "三": 4, "四": 5, "五": 6, "六": 7, "日": 1, "天": 1
    ]

    fileprivate static func isHyphenNumericDate(_ fragment: String) -> Bool {
        guard let rx = Rule.hyphenDateRegex else { return false }
        let ns = fragment as NSString
        let full = NSRange(location: 0, length: ns.length)
        return rx.firstMatch(in: fragment, range: full)?.range == full
    }

    static func parse(
        _ input: String,
        referenceDate: Date = .now,
        calendar: Calendar = PlanPolicy.calendar,
        ignoring: Set<String> = []
    ) -> NaturalDateMatch? {
        guard !input.isEmpty, input.count <= PlanPolicy.maxTitle else { return nil }
        let today = calendar.startOfDay(for: referenceDate)

        var ignoredRanges = [NSRange]()
        var dateMatches = [(range: NSRange, date: Date, text: String)]()
        var clockMatch: (range: NSRange, clock: PlanClock, text: String)?
        var durationMatch: (range: NSRange, minutes: Int, text: String)?

        let ns = input as NSString
        let full = NSRange(location: 0, length: ns.length)

        // Helper to match non-overlapping patterns cleanly
        func occupied(_ range: NSRange) -> Bool {
            for r in ignoredRanges where NSIntersectionRange(r, range).length > 0 { return true }
            for m in dateMatches where NSIntersectionRange(m.range, range).length > 0 { return true }
            if let c = clockMatch, NSIntersectionRange(c.range, range).length > 0 { return true }
            if let d = durationMatch, NSIntersectionRange(d.range, range).length > 0 { return true }
            if !ignoring.isEmpty, ignoring.contains(ns.substring(with: range)) {
                // Reserve ignored tokens so a later grammar cannot consume part of them.
                ignoredRanges.append(range)
                return true
            }
            return false
        }

        // 1. Explicit YYYY年M月D日
        if let rx = try? NSRegularExpression(pattern: #"(\d{4})年(\d{1,2})月(\d{1,2})日?"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let y = Int(ns.substring(with: match.range(at: 1))) ?? 0
                let m = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let d = Int(ns.substring(with: match.range(at: 3))) ?? 0
                if let date = validCivilDate(year: y, month: m, day: d, calendar: calendar) {
                    dateMatches.append((match.range, date, text))
                }
            }
        }

        // 2. Explicit M月D日
        if let rx = try? NSRegularExpression(pattern: #"(\d{1,2})月(\d{1,2})日"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let m = Int(ns.substring(with: match.range(at: 1))) ?? 0
                let d = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let year = calendar.component(.year, from: today)
                if let date = validCivilDate(year: year, month: m, day: d, calendar: calendar) {
                    dateMatches.append((match.range, date, text))
                }
            }
        }

        // 3. Numeric M/D or M-D (bounded so it doesn't collide with version numbers like 0.61.0 or times)
        if let rx = Rule.numericDateRegex {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let m = Int(ns.substring(with: match.range(at: 1))) ?? 0
                let separator = ns.substring(with: match.range(at: 2))
                let d = Int(ns.substring(with: match.range(at: 3))) ?? 0
                if separator == Rule.hyphen,
                   let swiftRange = Range(match.range, in: input),
                   isOrdinaryHyphenRange(text: text, range: swiftRange, in: input) {
                    continue
                }
                let year = calendar.component(.year, from: today)
                if let date = validCivilDate(year: year, month: m, day: d, calendar: calendar) {
                    dateMatches.append((match.range, date, text))
                }
            }
        }

        // 4. Relative offsets: +3d, +2w, +1m
        if let rx = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9])\+(\d{1,3})([dwmDWM])(?![A-Za-z0-9])"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let n = Int(ns.substring(with: match.range(at: 1))) ?? 0
                let unit = ns.substring(with: match.range(at: 2)).lowercased()
                let resolved: Date?
                switch unit {
                case "d": resolved = calendar.date(byAdding: .day, value: n, to: today)
                case "w": resolved = calendar.date(byAdding: .day, value: n * 7, to: today)
                case "m": resolved = calendar.date(byAdding: .month, value: n, to: today)
                default: resolved = nil
                }
                if let date = resolved, (try? PlanPolicy.validateDate(date)) != nil {
                    dateMatches.append((match.range, calendar.startOfDay(for: date), text))
                }
            }
        }

        // 5. Weekdays: 本周一..本周日, 下周一..下周日, 周一..周日
        if let rx = try? NSRegularExpression(pattern: #"(本周|下周|周)([一二三四五六日天])"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let prefix = ns.substring(with: match.range(at: 1))
                let ch = ns.substring(with: match.range(at: 2)).first
                guard let ch, let targetWeekday = weekdayMap[ch] else { continue }
                if let date = resolveWeekday(prefix: prefix, weekday: targetWeekday, today: today, calendar: calendar) {
                    dateMatches.append((match.range, date, text))
                }
            }
        }

        // 6. Relative Chinese words: 今天, 明天, 大后天, 后天
        if let rx = try? NSRegularExpression(pattern: #"(大后天|今天|明天|后天)"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let word = ns.substring(with: match.range)
                let offset: Int
                switch word {
                case "今天": offset = 0
                case "明天": offset = 1
                case "后天": offset = 2
                case "大后天": offset = 3
                default: continue
                }
                if let date = calendar.date(byAdding: .day, value: offset, to: today) {
                    dateMatches.append((match.range, date, word))
                }
            }
        }

        // 7. Clock: 上午9点半 / 下午3点 / 晚上8点15 / 10:30
        if let rx = try? NSRegularExpression(pattern: #"(上午|下午|晚上|中午)(\d{1,2})[点时](半|(\d{1,2})分?)?"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let period = ns.substring(with: match.range(at: 1))
                var hour = Int(ns.substring(with: match.range(at: 2))) ?? -1
                var minute = 0
                if match.range(at: 3).location != NSNotFound {
                    let tail = ns.substring(with: match.range(at: 3))
                    if tail == "半" { minute = 30 }
                    else if match.range(at: 4).location != NSNotFound {
                        minute = Int(ns.substring(with: match.range(at: 4))) ?? -1
                    }
                }
                if (period == "下午" || period == "晚上") && hour >= 1 && hour <= 11 { hour += 12 }
                if period == "中午" && hour >= 1 && hour <= 11 { hour = hour == 12 ? 12 : hour + 12 }
                let clock = PlanClock(hour: hour, minute: minute)
                if (try? clock.validate()) != nil {
                    clockMatch = (match.range, clock, text)
                    break
                }
            }
        }
        if clockMatch == nil,
           let rx = try? NSRegularExpression(pattern: #"(?<![:\d])([01]?\d|2[0-3]):([0-5]\d)(?![:\d])"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                let h = Int(ns.substring(with: match.range(at: 1))) ?? -1
                let m = Int(ns.substring(with: match.range(at: 2))) ?? -1
                let clock = PlanClock(hour: h, minute: m)
                if (try? clock.validate()) != nil {
                    clockMatch = (match.range, clock, text)
                    break
                }
            }
        }

        // 8. Duration: 30m, 1.5h, 2小时, 45分钟
        let minutesPerHour = Double(PlanClock.minutesPerHour)
        if let rx = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9.-])(\d+(?:\.\d+)?)\s*(小时|分钟|h|H|m|M)(?![A-Za-z0-9])"#) {
            for match in rx.matches(in: input, range: full) where !occupied(match.range) {
                let text = ns.substring(with: match.range)
                guard let num = Double(ns.substring(with: match.range(at: 1))) else { continue }
                let unit = ns.substring(with: match.range(at: 2)).lowercased()
                let scaledMinutes = (unit == "h" || unit == "小时") ? num * minutesPerHour : num
                if scaledMinutes.isFinite,
                   let mins = Int(exactly: scaledMinutes.rounded()),
                   PlanCapacitySettings.estimatedRange.contains(mins) {
                    durationMatch = (match.range, mins, text)
                    break
                }
            }
        }

        guard !dateMatches.isEmpty || clockMatch != nil || durationMatch != nil else { return nil }

        // Ambiguity guard: multiple distinct date tokens -> never guess!
        let distinctDays = Set(dateMatches.map(\.date))
        if distinctDays.count > 1 {
            return NaturalDateMatch(
                cleanedTitle: input.clean,
                plannedDay: nil, plannedClock: nil, estimatedMinutes: nil,
                ambiguous: true,
                matchedFragments: dateMatches.map(\.text)
            )
        }

        var rangesToStrip = [NSRange]()
        var fragments = [String]()
        if let firstDate = dateMatches.first {
            rangesToStrip.append(firstDate.range)
            fragments.append(firstDate.text)
        }
        if let c = clockMatch {
            rangesToStrip.append(c.range)
            fragments.append(c.text)
        }
        if let d = durationMatch {
            rangesToStrip.append(d.range)
            fragments.append(d.text)
        }

        let mutable = NSMutableString(string: input)
        for range in rangesToStrip.sorted(by: { $0.location > $1.location }) {
            mutable.replaceCharacters(in: range, with: " ")
        }
        let cleaned = (mutable as String)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .clean

        return NaturalDateMatch(
            cleanedTitle: cleaned.isEmpty ? input.clean : cleaned,
            plannedDay: dateMatches.first?.date,
            plannedClock: clockMatch?.clock,
            estimatedMinutes: durationMatch?.minutes,
            ambiguous: false,
            matchedFragments: fragments
        )
    }

    private static func validCivilDate(year: Int, month: Int, day: Int, calendar: Calendar) -> Date? {
        guard (PlanPolicy.minYear...PlanPolicy.maxYear).contains(year),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        let comps = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: comps),
              calendar.component(.year, from: date) == year,
              calendar.component(.month, from: date) == month,
              calendar.component(.day, from: date) == day,
              (try? PlanPolicy.validateDate(date)) != nil else { return nil }
        return calendar.startOfDay(for: date)
    }

    private static func resolveWeekday(prefix: String, weekday: Int, today: Date, calendar: Calendar) -> Date? {
        // Convert Gregorian weekday (Sun=1, Mon=2..Sat=7) to Monday-first offset (0..6).
        let targetOffset = (weekday + 5) % 7
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)?.start else { return nil }
        switch prefix {
        case "本周":
            return calendar.date(byAdding: .day, value: targetOffset, to: weekStart)
        case "下周":
            return calendar.date(byAdding: .day, value: targetOffset + 7, to: weekStart)
        default:
            // Nearest upcoming matching weekday (including today).
            let currentOffset = (calendar.component(.weekday, from: today) + 5) % 7
            let delta = (targetOffset - currentOffset + 7) % 7
            return calendar.date(byAdding: .day, value: delta, to: today)
        }
    }

    private static func isOrdinaryHyphenRange(text: String, range: Range<String.Index>, in input: String) -> Bool {
        if input.clean == text { return true }
        if range.lowerBound > input.startIndex {
            let prev = input[input.index(before: range.lowerBound)]
            if prev.isASCII && (prev.isLetter || prev == Rule.underscore) { return true }
        }
        if range.upperBound < input.endIndex {
            let next = input[range.upperBound]
            if next.isASCII && (next.isLetter || next == Rule.underscore) { return true }
        }
        var prefixEnd = range.lowerBound
        while prefixEnd > input.startIndex {
            let before = input.index(before: prefixEnd)
            if input[before].isWhitespace {
                prefixEnd = before
            } else {
                break
            }
        }
        let prefix = input[..<prefixEnd]
        if Rule.numberedPrefixes.contains(where: { prefix.hasSuffix($0) }) { return true }
        let prefixLower = prefix.lowercased()
        if Rule.englishNumberedPrefixes.contains(where: { word in
            guard prefixLower.hasSuffix(word),
                  let start = prefixLower.index(prefixLower.endIndex, offsetBy: -word.count,
                                                limitedBy: prefixLower.startIndex) else { return false }
            guard start > prefixLower.startIndex else { return true }
            let before = prefixLower[prefixLower.index(before: start)]
            return !(before.isASCII && (before.isLetter || before == Rule.underscore))
        }) {
            return true
        }
        let suffix = input[range.upperBound...]
        return Rule.numberedSuffixes.contains(where: { unit in
            guard suffix.hasPrefix(unit),
                  let end = suffix.index(suffix.startIndex, offsetBy: unit.count,
                                         limitedBy: suffix.endIndex) else { return false }
            return end == suffix.endIndex || (!suffix[end].isLetter && !suffix[end].isNumber)
        })
    }
}
