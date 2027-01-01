import Foundation
import IsleCore

enum QuickOpenPolicy {
    static let rowLimit = 60
    static let termLimit = 16
    static let tagPrefix: Character = "#"
    static let pathSeparator: Character = "/"
    static let breadcrumb = " \(pathSeparator) "
    static let separatorPattern = "\\s*" + NSRegularExpression.escapedPattern(for: String(pathSeparator)) + "\\s*"
    static let identifierLength = 8
    static let delay = Duration.milliseconds(70)

    enum Weight: Int {
        case path = 1, tag = 2, contains = 4, prefix = 7, exact = 10
    }
}

enum QuickOpenTarget: Hashable, Sendable {
    case library(UUID)
    case folder(UUID, UUID)
    case document(EntryKey)

    var libraryID: UUID {
        switch self {
        case let .library(id), let .folder(id, _): return id
        case let .document(key): return key.library
        }
    }

    var identifier: String {
        let length = QuickOpenPolicy.identifierLength
        let suffix = libraryID.uuidString.suffix(length)
        switch self {
        case .library: return String(suffix)
        case let .folder(_, id): return suffix + String(QuickOpenPolicy.pathSeparator) + id.uuidString.suffix(length)
        case let .document(key): return suffix + String(QuickOpenPolicy.pathSeparator) + key.document.uuidString.suffix(length)
        }
    }
}

struct QuickOpenPage: Sendable {
    struct Row: Identifiable, Sendable {
        let id: QuickOpenTarget
        let name: String
        let location: String
        let tag: String?
        let pinned: Bool
        let recent: Bool
        let disambiguation: String?
        let score: Int
    }

    let rows: [Row]
    let total: Int
}

/// A path match propagates to every child via one bit per term. Only the final
/// shortlist needs display breadcrumbs, even for very deep folder hierarchies.
struct QuickOpenQuery {
    struct Term {
        let bit: UInt64
        let name: String
        let parents: [String]
        let tagOnly: Bool
    }

    let terms: [Term]
    var isEmpty: Bool { terms.isEmpty }

    init(_ raw: String) throws {
        guard raw.utf8.count <= ReadingPolicy.maxQueryBytes, raw.count <= Policy.maxQuery,
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil else {
            throw Problem("搜索内容不能包含换行或控制字符，最多 \(Policy.maxQuery) 个字、\(ReadingPolicy.maxQueryBytes) 字节。")
        }
        let normalized = raw.replacingOccurrences(of: QuickOpenPolicy.separatorPattern,
                                                 with: String(QuickOpenPolicy.pathSeparator), options: .regularExpression)
        let parts = normalized.split(whereSeparator: \.isWhitespace)
        guard parts.count <= min(QuickOpenPolicy.termLimit, UInt64.bitWidth) else {
            throw Problem("一次最多输入 \(QuickOpenPolicy.termLimit) 个搜索词。")
        }
        terms = try parts.enumerated().map { offset, part in
            let tagOnly = part.first == QuickOpenPolicy.tagPrefix
            let key = Organization.key(String(tagOnly ? part.dropFirst() : part))
            guard !key.isEmpty, !tagOnly || !key.contains(QuickOpenPolicy.tagPrefix) else {
                throw Problem("井号后需要填写标签名。")
            }
            let path = tagOnly ? [key] : key.split(separator: QuickOpenPolicy.pathSeparator,
                                                    omittingEmptySubsequences: false).map(String.init)
            guard let name = path.last, !path.contains(where: \.isEmpty) else {
                throw Problem("路径中的每一级都要有名称，例如“项目/周报”。")
            }
            return Term(bit: 1 << offset, name: name, parents: path.dropLast().reversed(), tagOnly: tagOnly)
        }
    }

    struct Match {
        var score: Int?
        var pathBits: UInt64
        var tag: String?
    }

    func match(name: String, tags: [String] = [], parent: UUID?, inherited: UInt64,
               in tree: LibraryIndex, library: String, isRoot: Bool = false) -> Match {
        guard !terms.isEmpty else { return Match(score: 0, pathBits: inherited) }
        let title = Organization.key(name)
        var result = Match(score: 0, pathBits: inherited)
        var tagKeys: [String]?
        for term in terms {
            if !term.tagOnly, title.contains(term.name),
               term.parents.isEmpty || (!isRoot && matches(term.parents, parent: parent, in: tree, library: library)) {
                let weight: QuickOpenPolicy.Weight = title == term.name ? .exact :
                    (title.hasPrefix(term.name) ? .prefix : .contains)
                result.score? += weight.rawValue
                result.pathBits |= term.bit
            } else if term.parents.isEmpty, !tags.isEmpty,
                      let index = matchingTag(tags, keys: &tagKeys, term: term.name) {
                result.score? += QuickOpenPolicy.Weight.tag.rawValue
                if result.tag == nil { result.tag = tags[index] }
            } else if inherited & term.bit != 0 {
                result.score? += QuickOpenPolicy.Weight.path.rawValue
            } else {
                // A different term can still match this folder and benefit its descendants.
                result.score = nil
            }
        }
        return result
    }

    private func matchingTag(_ tags: [String], keys: inout [String]?, term: String) -> Int? {
        if keys == nil { keys = tags.map(Organization.key) }
        return keys?.firstIndex { $0.contains(term) }
    }

    private func matches(_ parents: [String], parent: UUID?, in tree: LibraryIndex, library: String) -> Bool {
        var next = parent
        for (index, part) in parents.enumerated() {
            guard let id = next else { return index == parents.count - 1 && library.contains(part) }
            guard let folder = tree.byID[id], Organization.key(folder.name).contains(part) else { return false }
            next = folder.parentID
        }
        return true
    }
}

enum QuickOpenSearch {
    private struct Candidate {
        let target: QuickOpenTarget
        let title: String
        let parent: UUID?
        let score: Int
        let recent: Int?
        let pin: Int?
        let modified: Date?
        let tag: String?

        func precedes(_ other: Self) -> Bool {
            if score != other.score { return score > other.score }
            if recent != other.recent { return (recent ?? .max) < (other.recent ?? .max) }
            if pin != other.pin { return (pin ?? .max) < (other.pin ?? .max) }
            if modified != other.modified { return (modified ?? .distantPast) > (other.modified ?? .distantPast) }
            return false
        }
    }

    private struct Ranking {
        let recent: [EntryKey: Int]
        let pins: [QuickOpenTarget: Int]
        var best = [Candidate]()
        var total = 0

        init(_ state: LocalState) {
            let visits = (state.visits ?? []).filter { $0.count > 0 && $0.date > .distantPast && $0.date < .distantFuture }
                .sorted { $0.date > $1.date }
            recent = Dictionary(visits.enumerated().map { ($1.key, $0) }, uniquingKeysWith: min)
            var pinned = (state.pinnedDocuments ?? []).map(QuickOpenTarget.document)
            for scope in state.pinned ?? [] {
                if case let .folder(library, folder) = scope { pinned.append(.folder(library, folder)) }
            }
            pins = Dictionary(pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        }

        mutating func offer(_ target: QuickOpenTarget, _ title: String, parent: UUID?, match: QuickOpenQuery.Match,
                            modified: Date? = nil) {
            guard let score = match.score else { return }
            total += 1
            var visit: Int?
            if case let .document(key) = target { visit = recent[key] }
            let candidate = Candidate(target: target, title: title, parent: parent, score: score, recent: visit,
                                      pin: pins[target], modified: modified, tag: match.tag)
            if best.count == QuickOpenPolicy.rowLimit, let last = best.last {
                guard candidate.precedes(last) else { return }
                best.removeLast()
            }
            let insertion = best.firstIndex { candidate.precedes($0) } ?? best.endIndex
            best.insert(candidate, at: insertion)
        }
    }

    static func run(_ raw: String, shelves: [Shelf], state: LocalState,
                    indexes: [UUID: LibraryIndex] = [:], documentsOnly: Bool = false) throws -> QuickOpenPage {
        let query = try QuickOpenQuery(raw)
        var ranking = Ranking(state)
        var trees = [UUID: LibraryIndex]()
        var names = [UUID: String]()
        for shelf in shelves where trees[shelf.id] == nil {
            try Task.checkCancellation()
            let library = shelf.library
            let tree = indexes[shelf.id] ?? LibraryIndex(library)
            trees[shelf.id] = tree
            names[shelf.id] = shelf.displayName
            let name = Organization.key(shelf.displayName)
            let root = query.match(name: name, parent: nil, inherited: 0, in: tree, library: name, isRoot: true)
            // Keep ancestor matches for documents, but never let a folder or
            // library displace a selectable document in the bounded shortlist.
            if !documentsOnly { ranking.offer(.library(shelf.id), shelf.displayName, parent: nil, match: root) }

            // Empty input only needs pinned folders. The validated shelf is the source of truth.
            var paths = [UUID: UInt64]()
            if query.isEmpty {
                for pin in ranking.pins.keys where !documentsOnly {
                    guard case let .folder(id, folder) = pin, id == shelf.id, let item = tree.byID[folder] else { continue }
                    ranking.offer(pin, item.name, parent: item.parentID, match: root)
                }
            } else {
                var pending = (tree.branches[nil] ?? []).reversed().map { ($0, root.pathBits) }
                while let (folder, inherited) = pending.popLast() {
                    try Task.checkCancellation()
                    guard paths[folder.id] == nil else { continue }
                    let match = query.match(name: folder.name, parent: folder.parentID, inherited: inherited,
                                            in: tree, library: name)
                    paths[folder.id] = match.pathBits
                    if !documentsOnly {
                        ranking.offer(.folder(shelf.id, folder.id), folder.name, parent: folder.parentID, match: match)
                    }
                    for child in (tree.branches[folder.id] ?? []).reversed() { pending.append((child, match.pathBits)) }
                }
            }

            var seen = Set<UUID>()
            for document in library.documents {
                try Task.checkCancellation()
                guard seen.insert(document.id).inserted else { continue }
                let inherited: UInt64
                if let parent = document.folderID {
                    guard tree.byID[parent] != nil else { continue }
                    if !query.isEmpty, paths[parent] == nil { continue }
                    inherited = paths[parent] ?? root.pathBits
                } else {
                    inherited = root.pathBits
                }
                let match = query.match(name: document.title, tags: document.tags, parent: document.folderID,
                                        inherited: inherited, in: tree, library: name)
                let key = EntryKey(library: shelf.id, document: document.id)
                ranking.offer(.document(key), document.title, parent: document.folderID, match: match, modified: document.modified)
            }
        }

        let locations = ranking.best.map { item in
            let id = item.target.libraryID
            guard let tree = trees[id], let name = names[id] else { return "" }
            if case .library = item.target { return "知识库 · \(tree.totals) 篇文档" }
            let path = tree.compactPath(to: item.parent)
            return path.isEmpty ? name : name + QuickOpenPolicy.breadcrumb + path
        }
        let duplicates = Dictionary(grouping: ranking.best.indices) { [ranking.best[$0].title, locations[$0]] }
        let rows = ranking.best.enumerated().map { index, item in
            let location = locations[index]
            let group = duplicates[[item.title, location]] ?? []
            let identifier = item.target.identifier
            let collision = group.count > 1 && group.contains { $0 != index && ranking.best[$0].target.identifier == identifier }
            let detail = collision ? "\(identifier) · \(index + 1)" : identifier
            return QuickOpenPage.Row(id: item.target, name: item.title, location: location, tag: item.tag,
                                     pinned: item.pin != nil, recent: item.recent != nil,
                                     disambiguation: group.count > 1 ? detail : nil, score: item.score)
        }
        return QuickOpenPage(rows: rows, total: ranking.total)
    }
}
