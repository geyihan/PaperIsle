import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机检索排序和过期交付")
struct SemanticRetrievalTests {
    private typealias Results = SemanticResults
    private func selection(_ docs: [Document]) -> SemanticSelection {
        let library = Library(id: UUID(), name: "合成资料", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: docs)
        return SemanticSelection(shelves: [.init(library: library, mode: .readOnly)],
                                 state: .init(order: .title), scope: .library(library.id))
    }

    private static func offline() -> SemanticEncoder {
        SemanticEncoder(detect: { _ in .english }, load: { _ in nil })
    }

    @Test func strongestEvidenceOnceAndLiteralFirst() throws {
        let input = selection([
            Document(title: "Exact", body: "Our release process"),
            Document(title: "Related", body: "Delivery"),
            Document(title: "Noise", body: "Unrelated")])
        let encoder = SemanticEncoder(detect: { _ in .english }) { _ in
            .init(revision: 1, dimension: 2) { text in
                switch text {
                case "release", "Exact": [1, 0]
                case "Related": [3, 3]
                case "Delivery": [4, 3]
                default: [0, 1]
                }
            }
        }
        let corpus = try SemanticCorpus(selection: input, intent: .init(query: "release"))
        let result = try Results.evaluate(corpus, encoder: encoder)
        #expect(result.inspected == 3)
        #expect(!result.usedFallback)
        #expect(result.hits.map(\.source.title) == ["Exact", "Related"])
        #expect(result.hits.map(\.method) == [.literal, .semantic])
        #expect(result.hits.map(\.excerpt.text) == ["Our release process", "Delivery"])
        #expect(result.hits.last?.rank.score == 0.8)
    }

    @Test func fallbackHasNoFabricatedSemanticMatches() throws {
        let original = Document(title: "Runbook", body: "Release guide")
        let input = selection([original, Document(title: "Checklist", body: "Release checklist"),
                               Document(title: "Notes", body: "Weather")])
        let library = try #require(input.shelves.first)
        let key = EntryKey(library: library.id, document: original.id)
        let corpus = try SemanticCorpus(selection: input, intent: .init(similarTo: key))
        let result = try Results.evaluate(corpus, encoder: Self.offline())
        #expect(result.usedFallback)
        #expect(result.hits.map(\.source.title) == ["Checklist"])
        #expect(result.hits.first?.method == .overlap)
        let prompt = try SemanticCorpus(selection: input, intent: .init(query: "publishing"))
        #expect(try Results.evaluate(prompt, encoder: Self.offline()).hits.isEmpty)
    }

    @Test func fullBudgetStableTieAndTruncation() throws {
        let count = SemanticPolicy.maxCandidates + 1
        let long = String(repeating: "release ", count: SemanticPolicy.maxPassageCharacters)
        let docs = (0..<count).map { Document(title: "Guide \($0)", body: long) }
        let corpus = try SemanticCorpus(selection: selection(docs), intent: .init(query: "release"))
        let result = try Results.evaluate(corpus, encoder: Self.offline())
        #expect(result.inspected == SemanticPolicy.maxCandidates)
        #expect(result.omitted == 1)
        #expect(result.truncated && result.limitedResults && result.usedFallback)
        #expect(result.hits.map(\.id) == corpus.candidates.prefix(SemanticPolicy.maxResults).map(\.id))
        #expect(result.hits.allSatisfy { $0.method == .literal })
    }

    @MainActor @Test func staleBeforeDelivery() async throws {
        let data = selection([Document(title: "Example", body: "release")])
        let intent = try SemanticIntent(query: "release")
        var calls = 0
        do {
            _ = try await Results.run(selection: data, intent: intent, makeEncoder: { Self.offline() }) {
                calls += 1
                return calls == 1
            }
            Issue.record("范围改变后不应交付")
        } catch is CancellationError {}
        #expect(calls == 2)
        let accepted = try await Results.run(selection: data, intent: intent, makeEncoder: { Self.offline() }) { true }
        #expect(accepted.hits.count == 1)
    }

    @Test func midBatchCancellation() async {
        let data = selection([Document(title: "Example", body: "notes")])
        let worker = Task {
            let encoder = SemanticEncoder(detect: { _ in .english }) { _ in
                .init(revision: 1, dimension: 2) { text in
                    if text == "Example" { withUnsafeCurrentTask { $0?.cancel() } }
                    return [1, 0]
                }
            }
            let corpus = try SemanticCorpus(selection: data, intent: .init(query: "release"))
            return try Results.evaluate(corpus, encoder: encoder)
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}
