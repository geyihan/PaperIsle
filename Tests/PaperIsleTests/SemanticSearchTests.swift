import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机语义检索输入与评分")
struct SemanticSearchTests {
    private typealias Vector = SemanticVector

    @Test func boundedLiteralAndSeed() throws {
        let max = String(repeating: "文", count: Policy.maxQuery)
        #expect(try SemanticIntent(query: max).source == .sentence(max))
        #expect(try SemanticIntent(query: "  tag:示例  ").source == .sentence("tag:示例"))
        for raw in ["", "  ", "a\nb", "a\u{2028}b", "a\u{0}b", max + "字",
                    "a" + String(repeating: "\u{0301}", count: ReadingPolicy.maxQueryBytes)] {
            #expect(throws: Problem.self) { try SemanticIntent(query: raw) }
        }
        let key = EntryKey(library: UUID(), document: UUID())
        #expect(SemanticIntent(similarTo: key).source == .similar(key))
    }

    @Test func scaleAndDirection() throws {
        for scale in [Double.leastNonzeroMagnitude, 1, Double.greatestFiniteMagnitude] {
            let a = try Vector([scale, 0], language: .english, revision: 1)
            let b = try Vector([0, scale], language: .english, revision: 1)
            let c = try Vector([-scale, 0], language: .english, revision: 1)
            let d = try Vector([scale, scale], language: .english, revision: 1)
            #expect(try a.cosine(with: a) == 1)
            #expect(try a.cosine(with: b) == 0)
            #expect(try a.cosine(with: c) == -1)
            #expect(try abs(a.cosine(with: d) - 1 / sqrt(2.0)) < 1e-12)
        }
    }

    @Test func invalidAndIncompatibleSpaces() throws {
        let oversized = [Double](repeating: 1, count: SemanticPolicy.maxDimensions + 1)
        for values: [Double] in [[], [0, 0], [.infinity], [1, .nan], oversized] {
            #expect(throws: Problem.self) { try Vector(values, language: .english, revision: 1) }
        }
        #expect(throws: Problem.self) { try Vector([1], language: .english, revision: 0) }
        let seed = try Vector([1], language: .english, revision: 1)
        for other in try [Vector([1], language: .simplifiedChinese, revision: 1),
                          Vector([1], language: .english, revision: 2),
                          Vector([1, 0], language: .english, revision: 1)] {
            #expect(throws: Problem.self) { try seed.cosine(with: other) }
        }
    }

    @Test func deterministicOrder() throws {
        let ranks = try [SemanticRank(score: 0.7, position: 2), SemanticRank(score: 0.9, position: 1),
                         SemanticRank(score: 0.7, position: 0)]
        #expect(ranks.sorted { $0.precedes($1) }.map(\.position) == [1, 0, 2])
        for score in [Double.nan, .infinity, -1.01, 1.01] {
            #expect(throws: Problem.self) { try SemanticRank(score: score, position: 0) }
        }
        for index in [-1, SemanticPolicy.maxCandidates] {
            #expect(throws: Problem.self) { try SemanticRank(score: 1, position: index) }
        }
    }
}
