import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("库内问答证据排序")
struct EvidenceRankingTests {
    private func corpus(_ bodies: [String], title: String = "文档") throws -> EvidenceCorpus {
        let docs = bodies.map { Document(title: title, body: $0) }
        let library = Library(id: UUID(), name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                              documents: docs)
        return try EvidenceCorpus(selection: .init(shelves: [Shelf(library: library, mode: .readOnly)],
                                                   state: .init(), scope: .all))
    }

    private func lines(_ input: String, _ data: EvidenceCorpus) throws -> [String] {
        try EvidenceRanking.rank(LibraryQuestion(input), in: data).map(\.text)
    }

    @Test func contextAloneIsInsufficientAndQuestionsAreNotAnswers() throws {
        let data = try corpus(["发布流程已经调整。", "生产环境备份周期是多少？", "备份的意义在于安全。"], title: "生产环境备份周期")
        #expect(try lines("生产环境备份周期是多少？", data).isEmpty)
    }

    @Test func preserveNumbersAndDoNotMergeNegations() throws {
        let data = try corpus(["API 2.11 支持离线访问。API 2.1 支持离线访问。API 2.1 不支持离线访问。"])
        let result = try lines("API 2.1 是否支持离线访问？", data)
        #expect(Set(result) == ["API 2.1 支持离线访问。", "API 2.1 不支持离线访问。"])
        #expect(try lines("API 2.10 是否支持离线访问？", data).isEmpty)
    }

    @Test func directYesNoStatementsAreNotDiscardedAsEchoes() throws {
        let data = try corpus(["Is backup encrypted. Backup is encrypted. Backup is not encrypted.", "API_KEY_2 已停用。"])
        #expect(try lines("Is backup encrypted?", data) == ["Backup is encrypted.", "Backup is not encrypted."])
        #expect(try lines("API_KEY_2", data) == ["API_KEY_2 已停用。"])
        #expect(try lines("API_KEY_20", data).isEmpty)
    }

    @Test func tiesFollowOriginalOrderAndCopiesDoNotConsumeSlots() throws {
        let data = try corpus(["Backup status green. Backup status green. Backup status blue. Backup status red."])
        let expected = ["Backup status green.", "Backup status blue."]
        #expect(try lines("What is the backup status?", data) == expected)
        #expect(try lines("What is the backup status?", data) == expected)
    }

    @Test func exactPhraseBeforePartialOverlap() throws {
        let data = try corpus(["备份文件每日更新，周期另行说明。备份周期为三天。"])
        #expect(try lines("备份周期是多少？", data).first == "备份周期为三天。")
    }

    @Test func bareNumbersCopiedPromptsAndPartialWordsDoNotQualify() throws {
        let sample = try corpus(["备份周期。 “备份周期是多少？” 需要重新检查备份方案。", "backup_key=42. Backups run daily."])
        #expect(try lines("备份周期是多少？", sample).isEmpty)
        #expect(try lines("42", sample).isEmpty)
        #expect(try lines("backup", sample).isEmpty)
    }

    @Test func headingCanBreakATieButCannotSupplyMissingNumbers() throws {
        let sample = try corpus(["## 配置\n\n备份周期为三天。\n\n## 备份周期 2.0\n\n备份周期为五天。"])
        #expect(try lines("备份周期是多少？", sample).first == "备份周期为五天。")
        #expect(try lines("2.0 备份周期是多少？", sample).isEmpty)
    }

    @Test func boundedResultsAndCancellation() async throws {
        let docs = (0..<QuestionPolicy.maxDocuments).map { index in
            (0..<QuestionPolicy.maxPassagesPerDocument).map { "备份周期为\(index)天，第\($0)条。" }.joined()
        }
        let data = try corpus(docs)
        #expect(data.coverage.partial && data.passages.count == QuestionPolicy.maxPassages)
        let question = try LibraryQuestion("备份周期是多少？")
        let results = try EvidenceRanking.rank(question, in: data)
        #expect(results.count == QuestionPolicy.maxResults)
        #expect(Dictionary(grouping: results, by: { $0.origin.key }).values.allSatisfy {
            $0.count <= QuestionPolicy.maxPerDocument
        })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EvidenceRanking.rank(question, in: data)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
