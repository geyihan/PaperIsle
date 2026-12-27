import Foundation
import IsleCore

/// Rank literal passages only. Metadata can break a tie, never supply a
/// missing subject, version or number. Scores are not confidence estimates.
enum EvidenceRanking {
    private enum Rule {
        static let minimumShared = 2
        static let coverageNumerator = 2
        static let coverageDenominator = 3
        static let questionMarks: Set<Character> = ["?", "？"]
        static let polarityMarkers = ["是否", "能否", "可否", "吗"]
        static let auxiliaries: Set<String> = [
            "is", "are", "was", "were", "do", "does", "did", "can", "could", "should", "will", "would"
        ]

        static func asksPolarity(_ text: String) -> Bool {
            if polarityMarkers.contains(where: { text.contains($0) }) { return true }
            return auxiliaries.contains(text.prefix(while: \.isLetter).lowercased())
        }
        static let closing: Set<Character> = ["”", "’", "」", "』", "）", ")", "\""]
    }

    private struct Match {
        let position: Int
        let shared: Int
        let exact: Int
        let context: Int

        func precedes(_ other: Match) -> Bool {
            if shared != other.shared { return shared > other.shared }
            if exact != other.exact { return exact > other.exact }
            if context != other.context { return context > other.context }
            return position < other.position
        }
    }

    private struct Query {
        let tokens: QuestionTerms
        let subjects: Set<String>
        let phrases: Set<String>
        let polarity: Bool

        init(_ question: LibraryQuestion) {
            tokens = question.tokens
            let values = tokens.numbers.filter { !$0.contains(where: \.isLetter) }
            subjects = tokens.terms.subtracting(values)
            phrases = Set(tokens.phrases).subtracting(values)
            polarity = Rule.asksPolarity(question.text)
        }

        func score(_ text: String) -> (shared: Int, exact: Int)? {
            guard let end = text.last(where: { !Rule.closing.contains($0) }),
                  !Rule.questionMarks.contains(end) else { return nil }
            let body = QuestionTerms(text)
            guard tokens.numbers.isSubset(of: body.numbers) else { return nil }
            let shared = subjects.intersection(body.terms).count
            guard shared >= min(Rule.minimumShared, subjects.count),
                  shared * Rule.coverageDenominator >= subjects.count * Rule.coverageNumerator,
                  !body.terms.isSubset(of: tokens.terms) ||
                    (polarity && body.terms == tokens.terms && !Rule.asksPolarity(text)) else { return nil }
            // Chinese runs may be embedded in a longer sentence. Latin words
            // and identifiers must match whole tokens, including underscores.
            var exact = 0
            for phrase in phrases {
                if body.terms.contains(phrase) {
                    exact += 1
                } else if phrase.unicodeScalars.first?.properties.isIdeographic == true,
                          body.phrases.contains(where: { $0.contains(phrase) }) {
                    exact += 1
                }
            }
            return (shared, exact)
        }
    }

    private struct Context {
        let key: EntryKey
        let sourceID: UUID?
        let locator: String?
        let shared: Int

        init(_ item: EvidencePassage, query: Query) {
            key = item.origin.key
            sourceID = item.origin.sourceID
            locator = item.locator
            let fields = [item.origin.title, item.origin.sourceName, locator].compactMap { $0 }
            shared = query.subjects.intersection(QuestionTerms(fields.joined(separator: " ")).terms).count
        }

        func matches(_ item: EvidencePassage) -> Bool {
            key == item.origin.key && sourceID == item.origin.sourceID && locator == item.locator
        }
    }

    static func rank(_ question: LibraryQuestion, in corpus: EvidenceCorpus) throws -> [EvidencePassage] {
        try Task.checkCancellation()
        let query = Query(question)
        guard !query.subjects.isEmpty else { return [] }
        var candidates = [Match]()
        var context: Context?
        for (position, passage) in corpus.passages.enumerated() {
            try Task.checkCancellation()
            guard let score = query.score(passage.text) else { continue }
            if context?.matches(passage) != true { context = Context(passage, query: query) }
            candidates.append(Match(position: position, shared: score.shared, exact: score.exact,
                                    context: context?.shared ?? 0))
        }
        try Task.checkCancellation()
        candidates.sort { $0.precedes($1) }
        var results = [EvidencePassage]()
        var counts = [EntryKey: Int]()
        var seen = Set<String>()
        for candidate in candidates {
            try Task.checkCancellation()
            let item = corpus.passages[candidate.position]
            let key = item.origin.key
            guard counts[key, default: 0] < QuestionPolicy.maxPerDocument,
                  seen.insert(item.text).inserted else { continue }
            counts[key, default: 0] += 1
            results.append(item)
            if results.count == QuestionPolicy.maxResults { break }
        }
        try Task.checkCancellation()
        return results
    }
}
