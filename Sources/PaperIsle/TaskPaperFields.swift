import Foundation
import IsleCore

/// Parse a single, unindented title. Keep the original attribute suffix for
/// export; parsing never resolves a tag by name or schedules a relative date.
struct TaskPaperFields: Equatable, Sendable {
    let title: String
    let tags: [String]
    let planned: String?
    let due: String?
    let deferred: String?
    let minutes: Int?
    let flagged: Bool
    let done: Bool
    let warnings: [String]
    let suffix: String
    /// The original label minus the completion token. Preserve all other
    /// attribute bytes, including spacing between fields, for SOP matching.
    let labelWithoutCompletion: String?

    private enum Field: String {
        case tags, planned, due, deferred = "defer", estimate, flagged, done
    }

    private enum Syntax {
        static let marker: Character = "@"
        static let open: Character = "("
        static let close: Character = ")"
        static let relative: Set<String> = ["today", "tomorrow", "yesterday"]
        static let maxAttributes = PlanPolicy.maxTags
        static let fieldName = "任务属性"
        static let taskName = "任务标题"
        static let tagName = "标签"
        static let invalid = Problem("属性格式无效，请检查括号、空格和重复字段。")
        static let badDate = Problem("日期、时间或相对日期无效。")
        static let badEstimate = Problem("估时须为范围内的正整数分钟或小时，例如 30m、2h。")
        static let badTags = Problem("标签不能为空、重复或超出数量限制。")
    }

    // Only a token boundary starts the suffix. An address in a title
    // (or inside an attribute value) must not become a new attribute.
    static func attributeStart(in text: String) -> String.Index {
        text.indices.first {
            text[$0] == Syntax.marker && ($0 == text.startIndex || text[text.index(before: $0)].isWhitespace)
        } ?? text.endIndex
    }

    init(_ raw: String, line: Int) throws {
        try Task.checkCancellation()
        do {
            guard (SOPOutline.Policy.firstLine...Policy.maxRecord).contains(line) else { throw Syntax.invalid }
            try PlanPolicy.checkInput(raw, Syntax.fieldName, limit: PlanPolicy.maxMarkdownLine)
            let text = raw.clean
            let start = Self.attributeStart(in: text)
            title = String(text[..<start]).clean
            try PlanPolicy.check(title, Syntax.taskName, limit: PlanPolicy.maxTitle)
            suffix = String(text[start...])
            var rest = suffix[...], seen = Set<String>(), notes = [String]()
            var values = [Field: String]()
            var completion: Range<String.Index>?
            while !rest.isEmpty {
                try Task.checkCancellation()
                let tokenStart = rest.startIndex
                guard seen.count < Syntax.maxAttributes, rest.popFirst() == Syntax.marker,
                      rest.first?.isLetter == true else { throw Syntax.invalid }
                let key = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                try PlanPolicy.check(String(key), Syntax.fieldName, limit: PlanPolicy.maxFacet)
                let name = String(key).lowercased()
                guard seen.insert(name).inserted else { throw Syntax.invalid }
                rest = rest[key.endIndex...]
                var value: String?
                if rest.first == Syntax.open {
                    rest.removeFirst()
                    guard let end = rest.firstIndex(of: Syntax.close), !rest[..<end].contains(Syntax.open)
                    else { throw Syntax.invalid }
                    let argument = String(rest[..<end]).clean
                    guard !argument.isEmpty else { throw Syntax.invalid }
                    value = argument
                    rest = rest[rest.index(after: end)...]
                }
                guard rest.isEmpty || rest.first?.isWhitespace == true else { throw Syntax.invalid }
                let tokenEnd = rest.startIndex
                rest = rest.drop(while: \.isWhitespace)
                guard let field = Field(rawValue: name) else {
                    notes.append("第 \(line) 行的 @\(key) 仅保留原文，不应用到任务。")
                    continue
                }
                switch field {
                case .flagged:
                    guard value == nil else { throw Syntax.invalid }
                case .done:
                    if let value { try Self.checkDate(value) }
                    completion = tokenStart..<tokenEnd
                case .planned, .due, .deferred:
                    guard let value else { throw Syntax.badDate }
                    try Self.checkDate(value)
                case .tags, .estimate:
                    guard value != nil else { throw Syntax.invalid }
                }
                values[field] = value ?? ""
            }
            tags = try values[.tags].map(Self.parseTags) ?? []
            planned = values[.planned]
            due = values[.due]
            deferred = values[.deferred]
            minutes = try values[.estimate].map(Self.estimate)
            flagged = values[.flagged] != nil
            done = completion != nil
            if let completion {
                let first = String(suffix[..<completion.lowerBound]).clean
                let last = String(suffix[completion.upperBound...]).clean
                labelWithoutCompletion = [title, first, last].filter { !$0.isEmpty }.joined(separator: " ")
            } else {
                labelWithoutCompletion = nil
            }
            warnings = notes
        } catch let problem as Problem {
            throw Problem("第 \(line) 行，\(problem.message)")
        }
    }

    private static func parseTags(_ text: String) throws -> [String] {
        guard text.utf8.count <= PlanPolicy.maxTagsText * MemoryLayout<Unicode.Scalar>.size else {
            throw Syntax.badTags
        }
        let items = text.components(separatedBy: PlanPolicy.tagSeparator)
        guard items.count <= PlanPolicy.maxTags else { throw Syntax.badTags }
        var names = Set<String>()
        return try items.map {
            let tag = $0.clean
            try PlanPolicy.check(tag, Syntax.tagName, limit: PlanPolicy.maxFacet)
            guard names.insert(Organization.key(tag)).inserted else { throw Syntax.badTags }
            return tag
        }
    }

    private static func estimate(_ value: String) throws -> Int {
        guard let match = value.wholeMatch(of: #/([1-9][0-9]*)([mh])/#),
              let amount = Int(match.1), PlanCapacitySettings.estimatedRange.contains(amount) else {
            throw Syntax.badEstimate
        }
        let minutes = match.2 == "h" ? amount * PlanClock.minutesPerHour : amount
        guard PlanCapacitySettings.estimatedRange.contains(minutes) else { throw Syntax.badEstimate }
        return minutes
    }

    private static func checkDate(_ value: String) throws {
        if Syntax.relative.contains(value) || value.wholeMatch(of: #/[+-][0-9]{1,3}[dwm]/#) != nil { return }
        guard absoluteComponents(value) != nil else { throw Syntax.badDate }
    }

    /// Shared by the converter and the writer. Validation here is independent
    /// of the device time zone. The writer also requires a unique local instant.
    static func absoluteComponents(_ value: String) -> DateComponents? {
        guard let match = value.wholeMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[ T]([0-9]{2}):([0-9]{2})(?::([0-9]{2}))?)?/#),
              let year = Int(match.1), (PlanPolicy.minYear...PlanPolicy.maxYear).contains(year),
              let month = Int(match.2), let day = Int(match.3) else { return nil }
        // These are civil components, not instants. A later scheduling action
        // must separately resolve its own time zone and daylight-saving gaps.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = DateComponents(year: year, month: month, day: day,
                                  hour: match.4.flatMap { Int($0) } ?? .zero,
                                  minute: match.5.flatMap { Int($0) } ?? .zero,
                                  second: match.6.flatMap { Int($0) } ?? .zero)
        return date.isValidDate(in: calendar) ? date : nil
    }
}
