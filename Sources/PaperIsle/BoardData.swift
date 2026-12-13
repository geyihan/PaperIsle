import Foundation
import IsleCore

/// A missing property has its own identity, even if a user actually wrote "未设置".
struct BoardStatus: Hashable, Identifiable, Sendable {
    private static let field = DocumentField.status.rawValue
    private static let emptyTitle = "未设置"
    static let unassigned = Self(value: nil)
    static let presets = [unassigned] + ["待处理", "进行中", "已完成"].map { Self(value: $0) }
    let value: String?
    var id: Self { self }

    var title: String {
        guard let value else { return Self.emptyTitle }
        return value == Self.emptyTitle ? "「\(value)」" : value
    }

    static func value(in document: Document) -> String? {
        document.attributes[field]
    }

    static func updating(_ document: Document, to value: String?) throws -> Document {
        try Details.validateAttributes(document.attributes)
        if let value {
            guard value.utf8.count <= Policy.maxAttributeValue * MemoryLayout<Unicode.Scalar>.size,
                  value.rangeOfCharacter(from: .newlines) == nil else {
                throw Problem("状态不能换行或超过 \(Policy.maxAttributeValue) 个字符。")
            }
        }
        var result = document
        result.attributes[field] = value
        try Details.validateAttributes(result.attributes)
        return result
    }
}

/// A drag carries no document text. The snapshot changes even when only the filter changes.
struct BoardCardTransfer: Codable, Sendable {
    let snapshot: UUID
    let key: EntryKey
}

/// Only visible column geometry is eligible. Reject empty space between columns,
/// offscreen portions of a scrolled lane and ambiguous or invalid coordinates.
struct BoardDropArea {
    let viewport: CGSize
    let frames: [BoardStatus: CGRect]

    func destination(at point: CGPoint) -> BoardStatus? {
        guard point.x.isFinite, point.y.isFinite, CGRect(origin: .zero, size: viewport).contains(point) else {
            return nil
        }
        var found: BoardStatus?
        for (status, frame) in frames where frame.contains(point) {
            guard found == nil else { return nil }
            found = status
        }
        return found
    }
}

struct BoardInput: Equatable, Sendable {
    let mount: Mount
    let revision: UUID
    let folderID: UUID?
    let query: String

    init(shelf: Shelf, folderID: UUID?, query: String) {
        self.mount = shelf.mount
        self.revision = shelf.library.revision
        self.folderID = folderID
        self.query = query
    }
}

struct BoardColumn: Identifiable, Sendable {
    let id: BoardStatus
    let entries: [Entry]
}

struct BoardReport: Sendable {
    static let stale = Problem("看板内容或权限已变化，未执行操作。请刷新后重试。")
    let input: BoardInput
    let id = UUID()
    let columns: [BoardColumn]
    let choices: [BoardStatus]
    let total: Int
    private let visible: [EntryKey: Entry]
    var count: Int { visible.count }

    init(shelf: Shelf, folderID: UUID?, query: String, previous: BoardReport? = nil) throws {
        let parsed = try AdvancedQuery(query)
        let library = shelf.library
        guard library.documents.count <= Policy.maxTopics,
              folderID == nil || library.folders.contains(where: { $0.id == folderID }) else { throw Self.stale }
        input = BoardInput(shelf: shelf, folderID: folderID, query: query)
        let scope = Scope.place(shelf.id, folderID)
        let included = library.documentIDs(in: folderID)
        guard Set(library.documents.map(\.id)).count == library.documents.count else { throw Self.stale }
        total = included.count
        var available = Set<BoardStatus>()
        for document in library.documents where included.contains(document.id) {
            try Task.checkCancellation()
            if let value = BoardStatus.value(in: document) { available.insert(BoardStatus(value: value)) }
        }

        let rows = Catalogue.evaluate(shelves: [shelf], state: LocalState(), scope: scope,
                                      query: parsed, relevance: false).entries
        try Task.checkCancellation()
        var byKey = [EntryKey: Entry](), groups = [BoardStatus: [Entry]]()
        for entry in rows {
            guard byKey.updateValue(entry, forKey: entry.id) == nil else { throw Self.stale }
            let status = BoardStatus(value: BoardStatus.value(in: entry.doc))
            groups[status, default: []].append(entry)
        }
        visible = byKey
        let extra = available.subtracting(BoardStatus.presets).sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? ($0.value ?? "") < ($1.value ?? "") : order == .orderedAscending
        }
        choices = BoardStatus.presets + extra
        // Keep occupied columns visible first, including custom columns in a read-only library.
        var arranged = choices.filter { groups[$0] != nil }
        if shelf.mode.writable {
            arranged += BoardStatus.presets.filter { groups[$0] == nil }
            // Moving the last card out of a column must not shuffle the remaining drop targets.
            if let previous, previous.input.query == query, previous.input.folderID == folderID,
               previous.input.mount == shelf.mount {
                let valid = Set(arranged)
                let retained = previous.columns.map(\.id).filter(valid.contains)
                let existing = Set(retained)
                arranged = retained + arranged.filter { !existing.contains($0) }
            }
        }
        columns = arranged.map { BoardColumn(id: $0, entries: groups[$0] ?? []) }
    }

    func transfer(for entry: Entry) -> BoardCardTransfer {
        BoardCardTransfer(snapshot: id, key: entry.id)
    }

    func source(_ transfers: [BoardCardTransfer], in shelf: Shelf) throws -> Entry {
        guard transfers.count == 1, let token = transfers.first, token.snapshot == id,
              shelf.mode.writable, shelf.mount == input.mount, shelf.library.revision == input.revision,
              let entry = visible[token.key],
              shelf.library.documents.first(where: { $0.id == entry.doc.id }) == entry.doc else { throw Self.stale }
        return entry
    }
}
