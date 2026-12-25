import Foundation
import IsleCore
import IsleStorage

/// Immutable document identities and bounded location hints for a single library revision.
struct LinkRepairDirectory: Sendable {
    enum Limits {
        static let identifierLength = 8
        static let root = "根目录"
        static let changed = Problem("文档或链接已变化，请关闭窗口后重新检查。")
        static let invalidQuery = Problem("搜索限单行 \(Policy.maxQuery) 字和 \(ReadingPolicy.maxQueryBytes) 个字节。")
    }

    struct Candidate: Identifiable, Sendable {
        let document: Document
        let path: String
        let identifier: String
        var id: UUID { document.id }
    }

    let entry: Entry
    let connecting: Bool
    let labels: [String]
    let initialLabel: String
    let documents: [UUID: Candidate]
    private let ordered: [Candidate]

    init(entry: Entry, mode: LinkRequest.Mode, index: LibraryIndex? = nil) throws {
        let library = entry.library
        guard library.documents.count <= Policy.maxTopics,
              Set(library.documents.map(\.id)).count == library.documents.count,
              let current = library.documents.first(where: { $0.id == entry.doc.id }),
              current == entry.doc, current.body.utf8.elementsEqual(entry.doc.body.utf8) else {
            throw Limits.changed
        }
        self.entry = entry
        let tree = index ?? LibraryIndex(library)
        func shortID(_ doc: Document) -> String { String(doc.id.uuidString.prefix(Limits.identifierLength)) }
        let prefixes = Dictionary(grouping: library.documents, by: shortID)
        var rows = [UUID: Candidate]()
        for doc in library.documents {
            try Task.checkCancellation()
            let prefix = shortID(doc)
            let path = tree.compactPath(to: doc.folderID)
            rows[doc.id] = Candidate(document: doc, path: path.isEmpty ? Limits.root : path,
                                     identifier: prefixes[prefix]?.count == 1 ? prefix : doc.id.uuidString)
        }
        documents = rows
        ordered = rows.values.filter { $0.id != current.id }.sorted {
            if $0.document.modified != $1.document.modified { return $0.document.modified > $1.document.modified }
            return $0.identifier < $1.identifier
        }
        switch mode {
        case .connect:
            connecting = true
            labels = []
            initialLabel = current.title
        case .repair(let requested):
            connecting = false
            let counts = try WikiLinks.counts(in: current.body)
            func resolved(_ name: String) -> Bool {
                current.references[name].flatMap { rows[$0] } != nil
            }
            let options = counts.keys.sorted { lhs, rhs in
                let included = resolved(lhs)
                if included != resolved(rhs) { return !included }
                return lhs < rhs
            }
            guard let first = options.first else { throw Problem("这篇文档没有可绑定的正文链接。") }
            if let requested, counts[requested] == nil { throw Limits.changed }
            labels = options
            initialLabel = requested ?? first
        }
    }

    func matches(_ shelf: Shelf?) -> Bool {
        guard let shelf else { return false }
        return entry.mode == shelf.mode && entry.library.id == shelf.id &&
            entry.library.revision == shelf.library.revision && entry.library.root == shelf.library.root
    }

    /// Keep all candidates reachable, including ones with a different title from the original label.
    func candidates(query: String, label: String) throws -> [Candidate] {
        guard query.utf8.count <= ReadingPolicy.maxQueryBytes, query.count <= Policy.maxQuery,
              query.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Limits.invalidQuery
        }
        let term = query.clean
        let preferred = connecting ? nil : Organization.key(label)
        var exact = [Candidate](), others = [Candidate]()
        for row in ordered {
            try Task.checkCancellation()
            guard term.isEmpty || row.document.title.localizedCaseInsensitiveContains(term) ||
                    row.path.localizedCaseInsensitiveContains(term) ||
                    row.document.id.uuidString.localizedCaseInsensitiveContains(term) ||
                    row.document.tags.contains(where: { $0.localizedCaseInsensitiveContains(term) }) else { continue }
            if let preferred, Organization.key(row.document.title) == preferred { exact.append(row) }
            else { others.append(row) }
        }
        return exact + others
    }

    func proposal(for candidate: UUID, label: String) throws -> LinkProposal {
        guard entry.mode.writable, candidate != entry.doc.id, let other = documents[candidate] else {
            throw Limits.changed
        }
        try WikiLinks.validateLabel(label)

        if !connecting {
            guard labels.contains(label) else { throw Limits.changed }
            return try LinkProposal.make(change: .bind(label: label, targetID: candidate), source: entry)
        }

        let source = Entry(library: entry.library, mode: entry.mode, doc: other.document)
        let labels = try WikiLinks.counts(in: source.doc.body)
        let target = entry.doc.id
        let key = Organization.key(label)
        // Prefer the exact spelling. Do not redirect an occupied label when creating an incoming link.
        let matches = labels.keys.filter { Organization.key($0) == key }
        let spelling: String
        if labels[label] != nil { spelling = label }
        else if matches.count > 1 { throw Problem("来源中有多个仅大小写不同的链接，请填写要绑定的原文。") }
        else { spelling = matches.first ?? label }
        if let prior = source.doc.references[spelling] {
            if prior == target { throw Problem("来源中的这处链接已经指向目标文档。") }
            throw Problem("这处链接已有其他绑定。请改用新文字，或从来源文档调整绑定。")
        }
        let change: WikiLinks.Change = labels[spelling] == nil
            ? .add(label: spelling, targetID: target) : .bind(label: spelling, targetID: target)
        return try LinkProposal.make(change: change, source: source)
    }
}
