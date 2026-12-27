import Foundation
import IsleCore

/// A bounded, in-memory excerpt. The offset is in the unmodified Markdown
/// body, in the same UTF-16 units used by the native text view.
struct SemanticPassage: Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case title
        case body(utf16Offset: Int)
    }

    let origin: Origin
    let text: String
}

struct SemanticSource: Identifiable, Equatable, Sendable {
    let id: EntryKey
    let revision: UUID
    let root: URL
    let title: String
    let passages: [SemanticPassage]
    let truncated: Bool

    fileprivate init(_ entry: Entry) throws {
        try LibraryFormat.validateName(entry.doc.title)
        id = entry.id
        revision = entry.library.revision
        root = entry.library.root
        title = entry.doc.title
        var parts = [SemanticPassage(origin: .title, text: title)]
        var rest = entry.doc.body[...]
        var offset = 0
        // Limit inspected chunks too, including blank passages. Never split
        // a grapheme or retain the full source through a Substring.
        for _ in 1..<SemanticPolicy.maxPassages {
            guard !rest.isEmpty else { break }
            try Task.checkCancellation()
            var end = rest.startIndex
            var bytes = 0
            for _ in 0..<SemanticPolicy.maxPassageCharacters {
                guard end != rest.endIndex else { break }
                let next = rest.index(after: end)
                bytes += rest[end..<next].utf8.count
                guard bytes <= SemanticPolicy.maxPassageBytes else { break }
                end = next
            }
            guard end > rest.startIndex else { break }
            let text = String(rest[..<end])
            if !text.clean.isEmpty {
                parts.append(.init(origin: .body(utf16Offset: offset), text: text))
            }
            offset += text.utf16.count
            rest = rest[end...]
        }
        passages = parts
        truncated = !rest.isEmpty
    }
}

/// The catalogue query and filters are mandatory restrictions. Semantic
/// matching can rerank this intersection but cannot widen the selection.
struct SemanticSelection: Sendable {
    let shelves: [Shelf]
    let state: LocalState
    let scope: Scope
    let query: String
    let filter: LibraryFilter
    let surface: BrowserSurface
    let recentLibrary: UUID?
    let relevance: Bool
    let recognized: OCRIndex

    init(shelves: [Shelf], state: LocalState, scope: Scope, query: String = "",
         filter: LibraryFilter = .init(), surface: BrowserSurface = .directory,
         recentLibrary: UUID? = nil, relevance: Bool = true, recognized: OCRIndex = .init()) {
        self.shelves = shelves
        self.state = state
        self.scope = scope
        self.query = query
        self.filter = filter
        self.surface = surface
        self.recentLibrary = recentLibrary
        self.relevance = relevance
        self.recognized = recognized
    }

    private func validate() throws {
        let mounted = Set(shelves.map(\.id))
        guard surface.accepts(scope), mounted.count == shelves.count,
              filter.recursive || scope.libraryID != nil else { throw SemanticPolicy.invalidScope }
        if let tag = filter.tag, try Organization.tags([tag]) != [tag] { throw SemanticPolicy.invalidScope }
        if let library = scope.libraryID {
            guard let shelf = shelves.first(where: { $0.id == library }) else { throw SemanticPolicy.invalidScope }
            if let id = scope.folderID, !shelf.library.folders.contains(where: { $0.id == id }) {
                throw SemanticPolicy.invalidScope
            }
        }
        if case .smart(let id) = scope {
            let matches = state.rules?.filter { $0.id == id } ?? []
            guard matches.count == 1, let rule = matches.first,
                  rule.libraryID.map(mounted.contains) ?? true else { throw SemanticPolicy.invalidScope }
            try rule.validate()
        }
        if surface == .recent, let recentLibrary, !mounted.contains(recentLibrary) {
            throw SemanticPolicy.invalidScope
        }
    }

    /// Shared by local retrieval and citation review. No candidate cap is applied here.
    func entries() throws -> [Entry] {
        try Task.checkCancellation()
        try validate()
        let parsed = try AdvancedQuery(query)
        let request = FolderBrowseRequest(surface: surface, scope: scope, query: query, filter: filter, state: state)
        let result = Catalogue.evaluate(shelves: shelves, state: request.state, scope: scope, query: parsed,
                                        filter: request.filter, relevance: relevance, recognized: recognized)
        try Task.checkCancellation()
        var seen = Set<EntryKey>()
        for entry in result.entries {
            guard seen.insert(entry.id).inserted else { throw SemanticPolicy.invalidScope }
        }
        guard surface == .recent else { return result.entries }
        let recent = Set((state.visits ?? []).map(\.key))
        return result.entries.filter { entry in
            recent.contains(entry.id) && (recentLibrary == nil || entry.library.id == recentLibrary)
        }
    }
}

struct SemanticCorpus: Sendable {
    enum Seed: Sendable {
        case sentence(String)
        case document(SemanticSource)
    }

    let seed: Seed
    let candidates: [SemanticSource]
    let omitted: Int
    let truncated: Bool

    init(selection: SemanticSelection, intent: SemanticIntent) throws {
        let entries = try selection.entries()
        let reference: SemanticSource?
        switch intent.source {
        case .sentence(let text):
            seed = .sentence(text)
            reference = nil
        case .similar(let key):
            guard let entry = entries.first(where: { $0.id == key }) else { throw SemanticPolicy.invalidSeed }
            let source = try SemanticSource(entry)
            seed = .document(source)
            reference = source
        }

        var values = [SemanticSource]()
        for entry in entries where entry.id != reference?.id {
            try Task.checkCancellation()
            guard values.count < SemanticPolicy.maxCandidates else { break }
            values.append(try SemanticSource(entry))
        }
        try Task.checkCancellation()
        candidates = values
        omitted = entries.count - values.count - (reference == nil ? 0 : 1)
        truncated = reference?.truncated == true || values.contains(where: \.truncated)
    }
}

extension SemanticPolicy {
    static let invalidScope = Problem("当前检索范围或筛选已失效，请重新选择。")
    static let invalidSeed = Problem("当前文档不在检索范围内，无法查找相似文档。")
}
