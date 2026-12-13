import Foundation

extension WikiLinks {
    package enum Change: Hashable, Sendable {
        case bind(label: String, targetID: UUID)
        case add(label: String, targetID: UUID)
    }

    package struct Preview: Sendable {
        package let document: Document
        package let label: String
        package let occurrences: Int
        package let targetID: UUID
        package let priorID: UUID?
        package let appended: Bool
    }

    /// Rebuild from one library only. A prepared document is never a source
    /// of authority for selecting a target or replacing unrelated bindings.
    package static func preview(_ change: Change, sourceID: UUID, in library: Library) throws -> Preview {
        try Task.checkCancellation()
        let label: String, targetID: UUID, append: Bool
        switch change {
        case let .bind(name, target): (label, targetID, append) = (name, target, false)
        case let .add(name, target): (label, targetID, append) = (name, target, true)
        }
        try validateLabel(label)
        guard sourceID != targetID else { throw Problem("来源和目标不能是同一篇文档。") }
        guard library.documents.count <= Policy.maxTopics else { throw LibraryFormat.invalid }
        var index = [UUID: Int]()
        for (offset, document) in library.documents.enumerated() {
            guard document.references.count <= Policy.maxReferences,
                  index.updateValue(offset, forKey: document.id) == nil else { throw LibraryFormat.invalid }
        }
        guard let source = index[sourceID], let target = index[targetID] else {
            throw Problem("来源或目标已不在当前知识库中，请重新选择。")
        }
        var document = library.documents[source]
        try LibraryFormat.validateName(document.title)
        try LibraryFormat.validateName(library.documents[target].title)
        try LibraryFormat.checkBody(document.body, hasSources: !document.sources.isEmpty)
        let prior = document.references[label]
        let matches = try counts(in: document.body)[label] ?? 0
        if append {
            guard prior == nil, matches == 0 else {
                throw Problem("来源已有同名链接，请绑定现有链接或改用其他文字。")
            }
            document.body = appending(label, to: document.body)
            try LibraryFormat.checkBody(document.body, hasSources: !document.sources.isEmpty)
            guard try counts(in: document.body)[label] == 1 else {
                throw Problem("无法追加有效链接，请检查来源文末是否有未闭合的代码围栏。")
            }
            _ = try LibraryFormat.Page.markdown(document)
        } else {
            guard matches > 0 else { throw Problem("来源正文中没有这个有效链接，请重新检查。") }
            guard prior != targetID else { throw Problem("链接已指向所选目标。") }
        }
        guard prior != nil || document.references.count < Policy.maxReferences else { throw Syntax.tooMany }
        if !document.references.values.contains(targetID) {
            try requireNoCycle(from: sourceID, to: targetID, in: library.documents, index: index)
        }
        document.references[label] = targetID
        return Preview(document: document, label: label, occurrences: append ? 1 : matches,
                       targetID: targetID, priorID: prior, appended: append)
    }

    /// Add just the missing line breaks. Never trim the original text or
    /// convert line endings. Mixed files follow the final existing ending.
    private static func appending(_ label: String, to body: String) -> String {
        let link = Syntax.opening + label + Syntax.closing
        guard !body.isEmpty else { return link }
        let ending = body.last(where: \.isNewline).map(String.init) ?? Syntax.fallbackEnding
        let trailing = body.suffix(Syntax.paragraphBreaks).reversed().prefix(while: \.isNewline).count
        return body + String(repeating: ending, count: Syntax.paragraphBreaks - trailing) + link
    }

    /// A new A -> B edge is cyclic only when B can already reach A.
    /// Ignore dangling targets and traverse each document at most once.
    private static func requireNoCycle(from source: UUID, to target: UUID,
                                       in documents: [Document], index: [UUID: Int]) throws {
        var stack = [target]
        var seen: Set<UUID> = [target]
        while let id = stack.popLast() {
            try Task.checkCancellation()
            guard let offset = index[id] else { continue }
            for next in documents[offset].references.values {
                guard next != source else {
                    throw Problem("目标已直接或间接引用来源，新增关联会形成循环。")
                }
                if seen.insert(next).inserted { stack.append(next) }
            }
        }
    }
}
