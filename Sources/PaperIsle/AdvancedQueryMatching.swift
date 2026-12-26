import Foundation
import IsleCore

struct SearchHit: Equatable, Sendable {
    let score: Int
    let term: String
    let sourceID: UUID?
    let snippet: String
    let location: String
    let segmentIndex: Int?
    let recognizedPage: Int?

    init(score: Int, term: String, sourceID: UUID?, snippet: String, location: String, segmentIndex: Int? = nil,
         recognizedPage: Int? = nil) {
        self.score = score
        self.term = term
        self.sourceID = sourceID
        self.snippet = snippet
        self.location = location
        self.segmentIndex = segmentIndex
        self.recognizedPage = recognizedPage
    }
}

extension AdvancedQuery {
    func evaluator(for library: Library) -> Evaluator { Evaluator(query: self, library: library) }

    struct Evaluator: Sendable {
        private let query: AdvancedQuery
        private let libraryID: UUID
        private let revision: UUID
        private let folders: Set<UUID>?
        private let includeRoot: Bool

        fileprivate init(query: AdvancedQuery, library: Library) {
            self.query = query
            libraryID = library.id
            revision = library.revision
            includeRoot = query.paths.allSatisfy(\.excluded)
            folders = query.paths.isEmpty ? nil : Self.allowedFolders(library.folders, query.paths)
        }

        // Resolve the path components once per library. Traversal stays iterative
        // for deep trees, with a separate visited set per positive or negative path.
        private static func allowedFolders(_ rows: [LibraryFolder], _ paths: [FolderPath]) -> Set<UUID> {
            var children = [UUID?: [UUID]]()
            var names = [UUID: String]()
            for row in rows {
                if Task.isCancelled { return [] }
                children[row.parentID, default: []].append(row.id)
                names[row.id] = Organization.key(row.name)
            }
            var allowed = Set(names.keys)
            for path in paths {
                guard let first = path.parts.first else { return [] }
                var stack = (path.anchored ? children[nil] ?? [] : Array(names.keys)).filter { names[$0] == first }
                for part in path.parts.dropFirst() {
                    stack = stack.flatMap { children[$0] ?? [] }.filter { names[$0] == part }
                }
                var subtree = Set<UUID>()
                while let id = stack.popLast() {
                    if Task.isCancelled { return [] }
                    if subtree.insert(id).inserted { stack.append(contentsOf: children[id] ?? []) }
                }
                if path.excluded { allowed.subtract(subtree) }
                else { allowed.formIntersection(subtree) }
            }
            return allowed
        }

        func match(_ entry: Entry) -> SearchHit? {
            var lookup = OCRLookup()
            return match(entry, recognized: &lookup)
        }

        func match(_ entry: Entry, recognized: inout OCRLookup) -> SearchHit? {
            let doc = entry.doc
            guard !Task.isCancelled, entry.library.id == libraryID, entry.library.revision == revision else { return nil }
            if let folders, !(doc.folderID.map(folders.contains) ?? includeRoot) { return nil }
            for condition in query.requirements where condition.test.accepts(entry) == condition.excluded { return nil }
            for term in query.exclusions {
                if Task.isCancelled || doc.matches(term) || recognized.find(term, in: doc) != nil { return nil }
            }

            // A term contributes its highest weight only once. An actual reading
            // target can differ from the field that earned the highest score.
            var score = 0
            var target: SearchHit?
            for term in query.terms {
                guard !Task.isCancelled else { return nil }
                let metadata = Self.metadata(term, doc)
                let text = Self.readable(term, doc) ?? Self.recognized(term, doc, lookup: &recognized)
                guard let best = metadata ?? text else { return nil }
                score += best.score
                if let text {
                    if target == nil || target?.term.isEmpty == true || (target?.sourceID != nil && text.sourceID == nil) {
                        target = text
                    }
                } else if target == nil || (target?.term.isEmpty == true && best.score > (target?.score ?? 0)) {
                    target = best
                }
            }
            return SearchHit(score: score, term: target?.term ?? "", sourceID: target?.sourceID,
                             snippet: target?.snippet ?? "", location: target?.location ?? "",
                             segmentIndex: target?.segmentIndex, recognizedPage: target?.recognizedPage)
        }

        private enum Weight: Int {
            case exactTitle = 120, title = 90, tag = 75, attribute = 60, filename = 50, body = 40, segment = 30, recognition = 25
        }

        private enum Location {
            static let title = "标题", tag = "标签", filename = "原件名", body = "正文"
            static let separator = " · ", ellipsis = "…"
        }

        static func material(_ term: String, _ doc: Document, lookup: inout OCRLookup) -> SearchHit? {
            metadata(term, doc) ?? readable(term, doc) ?? recognized(term, doc, lookup: &lookup)
        }

        private static func metadata(_ term: String, _ doc: Document) -> SearchHit? {
            func find(_ value: String, _ field: String, _ weight: Weight) -> SearchHit? {
                guard let range = value.range(of: term, options: .caseInsensitive, locale: .current) else { return nil }
                let exact = weight == .title && range == value.startIndex..<value.endIndex
                return SearchHit(score: (exact ? Weight.exactTitle : weight).rawValue, term: "", sourceID: nil,
                                 snippet: excerpt(value, around: range), location: field)
            }
            if let hit = find(doc.title, Location.title, .title) { return hit }
            for tag in doc.tags {
                if let hit = find(tag, Location.tag, .tag) { return hit }
            }
            for key in doc.attributes.keys.sorted() {
                if let hit = find(key, key, .attribute) { return hit }
                if let value = doc.attributes[key], let hit = find(value, key, .attribute) { return hit }
            }
            for source in doc.sources {
                if let hit = find(source.name, Location.filename, .filename) { return hit }
            }
            return nil
        }

        private static func readable(_ term: String, _ doc: Document) -> SearchHit? {
            if let range = doc.body.range(of: term, options: .caseInsensitive, locale: .current) {
                return SearchHit(score: Weight.body.rawValue, term: term, sourceID: nil,
                                 snippet: excerpt(doc.body, around: range), location: Location.body)
            }
            for source in doc.sources {
                for (index, segment) in source.segments.enumerated() {
                    if Task.isCancelled { return nil }
                    if let range = segment.text.range(of: term, options: .caseInsensitive, locale: .current) {
                        let location = [source.name, segment.locator].filter { !$0.isEmpty }.joined(separator: Location.separator)
                        return SearchHit(score: Weight.segment.rawValue, term: term, sourceID: source.id,
                                         snippet: excerpt(segment.text, around: range), location: location, segmentIndex: index)
                    }
                }
            }
            return nil
        }

        static func recognized(_ term: String, _ doc: Document, lookup: inout OCRLookup) -> SearchHit? {
            guard let (source, page, range) = lookup.find(term, in: doc) else { return nil }
            let label = [source.name, OCRRules.page(page.number), OCRRules.label].joined(separator: Location.separator)
            return SearchHit(score: Weight.recognition.rawValue, term: term, sourceID: source.id,
                             snippet: excerpt(page.text, around: range), location: label, recognizedPage: page.number)
        }

        private static func excerpt(_ text: String, around match: Range<String.Index>) -> String {
            let start = text.index(match.lowerBound, offsetBy: -Desktop.contextLength,
                                   limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(start, offsetBy: Desktop.summaryLength, limitedBy: text.endIndex) ?? text.endIndex
            let limit = max(end, match.upperBound)
            let snippet = text[start..<limit].components(separatedBy: .newlines).joined(separator: " ").clean
            return (start == text.startIndex ? "" : Location.ellipsis) + snippet + (limit == text.endIndex ? "" : Location.ellipsis)
        }
    }
}

private extension AdvancedQuery.Requirement {
    func accepts(_ entry: Entry) -> Bool {
        let doc = entry.doc
        switch self {
        case .tag(let key):
            return doc.tags.contains { Organization.key($0) == key }
        case .author(let key):
            return doc.attributes.contains { name, value in
                (name == DocumentField.author.rawValue || Organization.key(name) == AdvancedQuery.Field.author.rawValue)
                    && Organization.key(value) == key
            }
        case .library(let key):
            return Organization.key(entry.library.name) == key || Organization.key(entry.libraryName) == key
        case .kind(let kind):
            return kind.accepts(doc)
        case .suffix(let ext):
            return doc.sources.contains { source in
                let value = (source.name as NSString).pathExtension.lowercased()
                return value == ext || (ReadingPolicy.markdown.contains(ext) && ReadingPolicy.markdown.contains(value))
            }
        case .after(let start): return doc.modified >= start
        case .before(let end): return doc.modified < end
        }
    }
}
