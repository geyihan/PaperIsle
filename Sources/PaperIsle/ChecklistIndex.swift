import Foundation
import IsleCore
import OSLog

enum ChecklistScope: Hashable, Sendable {
    case all
    case library(UUID)
    case document(EntryKey)

    func includes(_ entry: EntryKey) -> Bool {
        switch self {
        case .all: return true
        case .library(let id): return id == entry.library
        case .document(let key): return key == entry
        }
    }
}

enum ChecklistStatus: String, CaseIterable, Sendable {
    case all = "全部"
    case pending = "未完成"
    case done = "已完成"

    func includes(_ item: ChecklistItem) -> Bool {
        switch self {
        case .all: return true
        case .pending: return !item.checked
        case .done: return item.checked
        }
    }
}

struct ChecklistFilter: Hashable, Sendable {
    var scope: ChecklistScope = .all
    var status: ChecklistStatus = .all
    var query = ""
    var page = 0
}

struct ChecklistRow: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let key: EntryKey
        let line: Int
    }
    let entry: Entry
    let item: ChecklistItem
    var id: ID { ID(key: entry.id, line: item.lineNumber) }

    func toggled(in current: Shelf?) throws -> Document {
        guard let current, current.id == entry.library.id, entry.mode.writable,
              current.mode == entry.mode, current.library.root == entry.library.root,
              current.library.revision == entry.library.revision,
              var doc = current.library.documents.first(where: { $0.id == entry.doc.id }),
              doc == entry.doc else { throw ChecklistIndex.unavailable }
        doc.body = try item.toggled(in: doc.body)
        return doc
    }
}

struct ChecklistPage: Sendable {
    fileprivate(set) var rows: [ChecklistRow] = []
    fileprivate(set) var total = 0
    fileprivate(set) var completed = 0
    fileprivate(set) var matched = 0
    var pending: Int { total - completed }
    var lastPage: Int { max(.zero, matched - 1) / Policy.textPageSize }
}

/// Lives only as long as the sheet. The cache budget limits retained parsing
/// work, not search coverage. Only the requested page keeps document snapshots.
actor ChecklistIndex {
    static let unavailable = Problem("文档已更改、断开或不可写。请重新打开清单。")
    private enum Budget {
        static let bytes = Policy.maxBytes
        static let items = Policy.maxNote
    }
    private struct Saved {
        let body: String
        let items: [ChecklistItem]
    }
    private var cache = [EntryKey: Saved]()
    private var bytes = 0
    private var count = 0

    private func tasks(in entry: Entry) throws -> [ChecklistItem] {
        let body = entry.doc.body
        guard body.utf8.count <= Policy.maxRecord else { throw MarkdownPolicy.limit }
        if let saved = cache[entry.id] {
            if saved.body.utf8.elementsEqual(body.utf8) { return saved.items }
            bytes -= saved.body.utf8.count
            count -= saved.items.count
            cache[entry.id] = nil
        }
        let items = try ChecklistParser.tasks(in: body)
        if bytes + body.utf8.count <= Budget.bytes, count + items.count <= Budget.items,
           cache.count < Desktop.maxMounts * Policy.maxTopics {
            cache[entry.id] = Saved(body: body, items: items)
            bytes += body.utf8.count
            count += items.count
        }
        return items
    }

    func results(in shelves: [Shelf], filter: ChecklistFilter) throws -> ChecklistPage {
        try MarkdownPolicy.field(filter.query)
        guard filter.page >= .zero, filter.page <= Int.max / Policy.textPageSize else {
            throw Problem("清单页码无效。")
        }
        let start = filter.page * Policy.textPageSize
        let query = filter.query.clean
        var result = ChecklistPage()
        var foundScope = filter.scope == .all
        for shelf in shelves {
            if filter.scope == .library(shelf.id) { foundScope = true }
            for document in shelf.library.documents {
                try Task.checkCancellation()
                let entry = Entry(library: shelf.library, mode: shelf.mode, doc: document)
                guard filter.scope.includes(entry.id) else { continue }
                foundScope = true
                let items = try tasks(in: entry)
                guard !items.isEmpty else { continue }
                let entireDocument = query.isEmpty || entry.libraryName.localizedCaseInsensitiveContains(query) ||
                    document.title.localizedCaseInsensitiveContains(query) ||
                    document.tags.contains { $0.localizedCaseInsensitiveContains(query) }
                for item in items {
                    guard entireDocument || item.text.localizedCaseInsensitiveContains(query) ||
                            item.heading?.localizedCaseInsensitiveContains(query) == true else { continue }
                    result.total += 1
                    if item.checked { result.completed += 1 }
                    guard filter.status.includes(item) else { continue }
                    if result.matched >= start && result.rows.count < Policy.textPageSize {
                        result.rows.append(ChecklistRow(entry: entry, item: item))
                    }
                    result.matched += 1
                }
            }
        }
        guard foundScope else { throw Self.unavailable }
        Desktop.log.info("Checklist scan finished: \(result.total) tasks, \(result.matched) matching")
        return result
    }
}

extension ChecklistRow {
    /// Render one in-memory variation with only the selected marker flipped.
    /// A single visible difference identifies the exact line even when headings,
    /// code examples and multiple tasks all contain the same formatted label.
    func highlightRange() -> NSRange? {
        var preview = entry.doc
        guard let changed = try? item.toggled(in: preview.body) else { return nil }
        preview.body = changed
        let page = ReadingPage(entry: entry, sourceID: nil)
        let alternate = Entry(library: entry.library, mode: entry.mode, doc: preview)
        let other = ReadingPage(entry: alternate, sourceID: nil).text
        let original = page.text as NSString
        guard original.length == other.utf16.count,
              let index = zip(page.text.utf16, other.utf16).enumerated()
                .first(where: { $0.element.0 != $0.element.1 })?.offset,
              let run = page.runs.first(where: { $0.style == .body && NSLocationInRange(index, $0.range) })
        else { return nil }
        let marker = NSRange(location: index, length: item.markerRange.length)
        let replacement = item.checked ? ChecklistSyntax.pending : ChecklistSyntax.complete
        let sourceMark = (entry.doc.body as NSString).substring(with: item.markerRange)
        guard original.substring(with: marker) == sourceMark,
              original.replacingCharacters(in: marker, with: replacement).utf8.elementsEqual(other.utf8) else {
            return nil
        }
        var start = 0, end = 0
        original.getLineStart(&start, end: nil, contentsEnd: &end, for: marker)
        let range = NSRange(location: start, length: end - start)
        guard range.length > .zero, NSIntersectionRange(run.range, range) == range else { return nil }
        return range
    }
}
