import Foundation
import IsleCore
import OSLog

/// The result holds only the returned quotations, their anchors and scope
/// keys. Never retain the full corpus, catalogue state or a copy of the prompt.
struct LibraryAnswer: Sendable {
    enum State: Equatable, Sendable {
        case emptyScope, noPassages, insufficient, quotations
    }

    let state: State
    let coverage: EvidenceCorpus.Coverage
    let quotations: [EvidencePassage]
    private let checked: Set<EntryKey>?

    init(_ question: LibraryQuestion, selection: SemanticSelection, checked: Set<EntryKey>? = nil) throws {
        try Task.checkCancellation()
        let corpus = try EvidenceCorpus(selection: selection, checked: checked)
        let matches = try EvidenceRanking.rank(question, in: corpus)
        try Task.checkCancellation()
        self.checked = checked
        coverage = corpus.coverage
        quotations = matches
        if coverage.eligible == 0 {
            state = .emptyScope
        } else if corpus.passages.isEmpty {
            state = .noPassages
        } else {
            state = matches.isEmpty ? .insufficient : .quotations
        }
        Policy.logger.debug("Local quotation search completed, count \(matches.count, privacy: .public)")
    }

    /// Recheck the originating selection and exact displayed bytes. This is a
    /// memory check only. Navigation must still verify the saved revision.
    func current(_ id: EvidencePassage.ID, selection: SemanticSelection,
                 checked: Set<EntryKey>?) throws -> (Entry, EvidencePassage) {
        try Task.checkCancellation()
        guard self.checked == checked, let quote = quotations.first(where: { $0.id == id }) else {
            throw QuestionPolicy.stale
        }
        do {
            let documents = try EvidenceCorpus.documents(selection, checked: checked)
            guard let entry = documents.prefix(QuestionPolicy.maxDocuments).first(where: { $0.id == id.key }),
                  try EvidenceCorpus.confirms(quote, in: entry) else { throw QuestionPolicy.stale }
            try Task.checkCancellation()
            return (entry, quote)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QuestionPolicy.stale
        }
    }
}

enum AnswerText {
    static let separator = " · "
    static let note = "笔记正文"
    static let truncated = "部分文字超出本次处理上限"
    static let limitation = "仅列出匹配的原文，最多 \(QuestionPolicy.maxResults) 条。不同出处可能互相矛盾，请核对原文。"

    static func status(_ state: LibraryAnswer.State) -> String {
        switch state {
        case .emptyScope: "当前范围内没有文档。"
        case .noPassages: "当前范围没有可供核对的正文片段。"
        case .insufficient: "已检查的文字中没有足够的证据回答这个问题。"
        case .quotations: "相关原文"
        }
    }

    static func summary(_ coverage: EvidenceCorpus.Coverage) -> String {
        var parts = ["已检查 \(coverage.inspected) 篇"]
        if coverage.omitted > 0 { parts.append("另有 \(coverage.omitted) 篇未检查") }
        if coverage.unavailable > 0 { parts.append("\(coverage.unavailable) 处材料不可用") }
        if coverage.truncated { parts.append(truncated) }
        return parts.joined(separator: separator)
    }

    static func citation(_ quote: EvidencePassage) -> String {
        let origin = quote.origin
        var parts = [origin.libraryName, origin.title, origin.sourceName ?? note]
        if let locator = quote.locator { parts.append(locator) }
        else if let index = quote.segment { parts.append("第 \(index + 1) 段") }
        return parts.joined(separator: separator)
    }
}
