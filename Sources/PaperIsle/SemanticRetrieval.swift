import Foundation
import IsleCore
import OSLog

struct SemanticResults: Sendable {
    enum Method: Sendable { case literal, semantic, overlap }

    struct Hit: Identifiable, Sendable {
        let source: SemanticSource
        let excerpt: SemanticPassage
        let method: Method
        let rank: SemanticRank
        var id: EntryKey { source.id }
    }

    let hits: [Hit]
    let inspected: Int
    let omitted: Int
    let truncated: Bool
    let limitedResults: Bool
    let usedFallback: Bool

    private typealias Representation = SemanticEncoder.Representation

    /// The owner supplies the current selection check. Even a completed worker
    /// cannot return results to a replaced query or a dismissed panel.
    @MainActor
    static func run(selection: SemanticSelection, intent: SemanticIntent,
                    makeEncoder: @escaping @Sendable () -> SemanticEncoder = { SemanticEncoder() },
                    isCurrent: () -> Bool) async throws -> Self {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let trace = UUID().uuidString
        SemanticPolicy.log.info("Local retrieval started \(trace, privacy: .public)")
        let job = Task.detached(priority: .userInitiated) {
            let corpus = try SemanticCorpus(selection: selection, intent: intent)
            return try evaluate(corpus, encoder: makeEncoder())
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            SemanticPolicy.log.info("Local retrieval finished \(trace, privacy: .public) hits=\(result.hits.count, privacy: .public)")
            return result
        } catch is CancellationError {
            SemanticPolicy.log.info("Local retrieval cancelled \(trace, privacy: .public)")
            throw CancellationError()
        } catch {
            SemanticPolicy.log.error("Local retrieval failed \(trace, privacy: .public)")
            throw error
        }
    }

    static func evaluate(_ corpus: SemanticCorpus, encoder: SemanticEncoder,
                         allowTaskOverlap: Bool = false) throws -> Self {
        try Task.checkCancellation()
        let seeds: [Representation]
        let recommending: Bool
        switch corpus.seed {
        case .sentence(let text):
            seeds = [try encoder.encode(text)]
            recommending = false
        case .document(let document):
            seeds = try document.passages.map { try encoder.encode($0.text) }
            recommending = true
        }
        var fallback = seeds.contains { $0.fallback != nil }
        var best = [Hit]()
        // Keep only seed vectors and one candidate passage live. Bound the
        // retained results even when every passage passes the threshold.
        var hitCount = 0
        for (index, source) in corpus.candidates.enumerated() {
            try Task.checkCancellation()
            let winner: Hit? = try autoreleasepool {
                var winner: Hit?
                for passage in source.passages {
                    let value = try encoder.encode(passage.text)
                    if value.fallback != nil { fallback = true }
                    for seed in seeds {
                        try Task.checkCancellation()
                        let method: Method
                        let score: Double
                        if !recommending && value.contains(seed) {
                            method = .literal
                            score = SemanticPolicy.cosineRange.upperBound
                        } else if let cosine = value.similarity(to: seed) {
                            guard cosine >= SemanticPolicy.minimumCosine else { continue }
                            method = .semantic
                            score = cosine
                        } else {
                            fallback = true
                            guard recommending || allowTaskOverlap,
                                  let shared = overlap(seed.text, passage.text) else { continue }
                            method = .overlap
                            score = shared
                        }
                        if let prior = winner, prior.rank.score >= score,
                           !(prior.rank.score == score && method == .literal && prior.method != .literal) { continue }
                        let rank = try SemanticRank(score: score, position: index)
                        winner = Hit(source: source, excerpt: passage, method: method, rank: rank)
                    }
                    if winner?.method == .literal { break }
                }
                return winner
            }
            guard let winner else { continue }
            hitCount += 1
            let position = best.firstIndex { winner.rank.precedes($0.rank) } ?? best.endIndex
            best.insert(winner, at: position)
            if best.count > SemanticPolicy.maxResults { best.removeLast() }
        }
        try Task.checkCancellation()
        return Self(hits: best, inspected: corpus.candidates.count, omitted: corpus.omitted,
                    truncated: corpus.truncated, limitedResults: hitCount > best.count, usedFallback: fallback)
    }

    /// Sørensen–Dice over adjacent letters and digits. This is explicitly
    /// labelled as textual overlap, never as a system model prediction.
    private static func overlap(_ lhs: String, _ rhs: String) -> Double? {
        func pairs(_ text: String) -> Set<String> {
            var values = Set<String>()
            var previous: Character?
            for c in text.lowercased() {
                guard c.isLetter || c.isNumber else { previous = nil; continue }
                if let previous { values.insert(String([previous, c])) }
                previous = c
            }
            return values
        }
        let a = pairs(lhs), b = pairs(rhs)
        let count = a.intersection(b).count
        guard count >= SemanticPolicy.minimumSharedPairs else { return nil }
        let score = SemanticPolicy.diceMultiplier * Double(count) / Double(a.count + b.count)
        return score >= SemanticPolicy.minimumOverlap ? score : nil
    }
}

extension SemanticPolicy {
    static let log = Logger(subsystem: Policy.subsystem, category: "local-retrieval")
    static let minimumCosine = 0.65
    static let minimumOverlap = 0.35
    static let minimumSharedPairs = 2
    static let diceMultiplier = 2.0
}
