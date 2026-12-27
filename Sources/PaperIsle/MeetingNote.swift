import SwiftUI
import IsleCore
import IsleStorage
import OSLog

enum MeetingNotePolicy: LocalArchivePolicy {
    static let file = "meeting-notes.json"
    static let maxBytes = 2 * Policy.mebibyte
    static let maxEntries = 4096, schema = 1
    static let unavailable = Problem("会议关联或目标暂不可用，未改投其他目录。请核对原知识库与本机记录。")
    static let stale = Problem("场次、会议记录或文档有变化，请重新读取。")
    static let header = "会议纪要 · ", subject = "主题　", time = "时间　", place = "地点　"
    static let topics = "## 会议议题", discussion = "## 讨论记录", result = "## 会议结论"
    static let actionHeading = "行动项", actions = "## " + actionHeading
    static let materials = "## 关联资料", paragraph = "\n\n"
    static let library = "保存到", choose = "选择可写知识库"
    static let create = "创建纪要", open = "打开已有纪要", resume = "继续保存原草稿"
    static let privacy = "仅保存所选会议的标题、时间和地点。共享目录中的纪要将对该目录的读者可见。"
    static let pending = "原目标未完成保存，恢复草稿仍在本机。"
}

struct MeetingNote: Codable, Equatable, Sendable {
    typealias Rule = MeetingNotePolicy
    struct Draft: Codable, Equatable, Sendable {
        let folder: UUID?
        let destination: String
        let title: String
        let body: String
    }

    let occurrence: String
    let key: EntryKey
    var draft: Draft?

    init(_ row: Meeting, library: Library, folder: UUID?) throws {
        occurrence = row.id
        key = EntryKey(library: library.id, document: UUID())
        let text = [Rule.subject + ClippingMarkdown.literal(row.title), Rule.time + MeetingUI.time(row),
                    Rule.place + ClippingMarkdown.literal(row.location), Rule.topics, Rule.discussion,
                    Rule.result, Rule.actions, Rule.materials].joined(separator: Rule.paragraph)
        let title = String((Rule.header + row.title).prefix(Policy.maxName)).clean
        draft = Draft(folder: folder, destination: LibraryFormat.sha(Data(library.root.path.utf8)),
                      title: title, body: text)
        try validate()
    }

    func validate() throws {
        guard LibraryFormat.validDigest(occurrence) else { throw Rule.unavailable }
        if let draft {
            try LibraryFormat.validateName(draft.title)
            try MarkdownPolicy.validate(draft.body)
            guard LibraryFormat.validDigest(draft.destination), !draft.body.clean.isEmpty else { throw Rule.unavailable }
        }
    }

    /// Show permissions for exactly the destination that a retry can use.
    func destination(in shelves: [Shelf]) -> Shelf? {
        guard let draft, let shelf = shelves.first(where: { $0.id == key.library }), shelf.mode.writable,
              draft.destination == LibraryFormat.sha(Data(shelf.library.root.path.utf8)),
              draft.folder.map({ id in shelf.library.folders.contains { $0.id == id } }) ?? true
        else { return nil }
        return shelf
    }

    func document(in shelf: Shelf) throws -> Document {
        try validate()
        guard let draft, destination(in: [shelf]) != nil,
              !shelf.library.documents.contains(where: { $0.id == key.document })
        else { throw Rule.unavailable }
        return Document(id: key.document, title: draft.title, body: draft.body, folderID: draft.folder)
    }
}

/// Store a reservation before creating a document. A crash between files leaves
/// the original UUID available for reconciliation, never a second destination.
struct MeetingBook: Sendable {
    typealias Rule = MeetingNotePolicy
    private typealias File = LocalArchiveFile<Rule>
    private struct Records: Codable {
        let schema: Int
        let rows: [MeetingNote]
    }
    let home: URL
    private let baseline: Data?
    private let records: [String: MeetingNote]
    subscript(_ row: Meeting) -> MeetingNote? { records[row.id] }

    /// Reservations also have to be withheld from ordinary material lists.
    /// Only completed documents can be looked up by their occurrence.
    func briefBindings() -> (registered: Set<EntryKey>, saved: [EntryKey: String]) {
        var registered = Set<EntryKey>(), saved = [EntryKey: String]()
        for note in records.values {
            registered.insert(note.key)
            if note.draft == nil { saved[note.key] = note.occurrence }
        }
        return (registered, saved)
    }

    init(home: URL) throws {
        self.home = home
        baseline = try File(home: home).read()
        var entries = [String: MeetingNote](), keys = Set<EntryKey>()
        if let baseline {
            let book = try JSONDecoder().decode(Records.self, from: baseline)
            guard book.schema == Rule.schema, book.rows.count <= Rule.maxEntries else { throw Rule.unavailable }
            for note in book.rows {
                try note.validate()
                guard keys.insert(note.key).inserted, entries.updateValue(note, forKey: note.occurrence) == nil
                else { throw Rule.unavailable }
            }
        }
        records = entries
    }

    func check() throws {
        guard try File(home: home).read() == baseline else { throw Rule.stale }
    }

    func publish(_ note: MeetingNote) throws -> Self {
        try note.validate()
        var next = records
        if var existing = next[note.occurrence] {
            guard existing.draft != nil else { throw Rule.stale }
            existing.draft = nil
            guard existing == note else { throw Rule.stale }
        } else {
            guard note.draft != nil, next.count < Rule.maxEntries,
                  !next.values.contains(where: { $0.key == note.key }) else { throw Rule.unavailable }
        }
        next[note.occurrence] = note
        let data = try JSONEncoder().encode(Records(schema: Rule.schema, rows: Array(next.values)))
        guard data.count <= Rule.maxBytes else { throw Rule.unavailable }
        try File(home: home).publish(data, replacing: baseline)
        return try Self(home: home)
    }
}

extension MeetingBook {
    @MainActor func save(_ row: Meeting, library: UUID?, folder: UUID?, model: Workspace,
                         verify: @escaping @Sendable () throws -> Void) async throws -> MeetingBook {
        try Task.checkCancellation()
        guard model.files.home == home, !model.inProgress else { throw Rule.stale }
        let existing = self[row]
        var note: MeetingNote
        if let existing {
            guard existing.draft != nil else { throw Rule.stale }
            note = existing
        } else {
            guard let library, let target = model.shelves.first(where: { $0.id == library })
            else { throw Rule.unavailable }
            note = try MeetingNote(row, library: target.library, folder: folder)
        }
        let candidate = note
        let reserved = try await Task.detached(priority: .userInitiated) {
            try verify()
            try check()
            return try existing == nil ? publish(candidate) : self
        }.value
        try Task.checkCancellation()
        guard reserved[row] == note else { throw Rule.stale }
        if model.materialEntry(note.key) == nil {
            try await model.createMeetingNote(note, book: reserved, verify: verify)
        }
        guard let entry = model.materialEntry(note.key), let draft = note.draft,
              draft.destination == LibraryFormat.sha(Data(entry.library.root.path.utf8)),
              entry.doc.body.utf8.elementsEqual(draft.body.utf8), entry.doc.title.utf8.elementsEqual(draft.title.utf8),
              entry.doc.folderID == draft.folder else { throw Rule.stale }
        note.draft = nil
        let saved = note
        return try await Task.detached(priority: .userInitiated) {
            try Self.verify(entry)
            let result = try reserved.publish(saved)
            MeetingPolicy.log.info("Verified meeting note and committed local binding")
            return result
        }.value
    }

    static func verify(_ entry: Entry) throws {
        let disk = try LibraryStore.loadSelection(at: entry.library.root, ids: [entry.doc.id],
            expectedLibraryID: entry.library.id)
        guard let doc = disk.documents.first(where: { $0.id == entry.doc.id }),
              CitationDocument(entry: entry).matches(Entry(library: disk, mode: entry.mode, doc: doc))
        else { throw Rule.stale }
    }
}

struct MeetingNotePane: View {
    typealias UI = MeetingNotePolicy
    @ObservedObject var model: Workspace
    let row: Meeting
    let request: MeetingRequest
    @Environment(\.dismiss) private var dismiss
    @UIState private var book: MeetingBook?
    @UIState private var library: UUID?
    @UIState private var folder: UUID?
    @UIState private var issue: String?
    @UIState private var busy = false
    private var shelf: Shelf? { model.writable.first { $0.id == library } }

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Divider()
            if let book {
                if let note = book[row] {
                    if note.draft == nil {
                        Button(UI.open) { submit(book, open: note.key) }
                        MeetingActionPane(model: model, meeting: row, request: request, book: book, key: note.key)
                    } else {
                        Text(UI.pending)
                        if let draft = note.draft {
                            Text(verbatim: draft.title).font(.headline)
                            Text(verbatim: draft.body).textSelection(.enabled)
                        }
                        if let target = note.destination(in: model.writable), let draft = note.draft {
                            Text(verbatim: target.displayName + " · " + target.library.folderPath(draft.folder))
                            MCPDestinationNotice(library: target.library, folderID: draft.folder)
                            Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                            Button(UI.resume) { submit(book) }
                        } else {
                            Text(UI.unavailable.message).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Picker(UI.library, selection: $library) {
                        Text(UI.choose).tag(UUID?.none)
                        ForEach(model.writable) { Text(verbatim: $0.displayName).tag(Optional($0.id)) }
                    }.onChange(of: library) { _, _ in folder = nil }
                    if let shelf {
                        FolderPicker(library: shelf.library, selection: $folder)
                        MCPDestinationNotice(library: shelf.library, folderID: folder)
                    }
                    Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
                    Button(UI.create) { submit(book) }.disabled(shelf == nil)
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.red) }
            if busy { ProgressView() }
        }.disabled(busy).interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    private func reload() async {
        let home = model.files.home
        do { book = try await Task.detached { try MeetingBook(home: home) }.value }
        catch { issue = UI.unavailable.message; book = nil }
    }

    private func submit(_ input: MeetingBook, open key: EntryKey? = nil) {
        guard !busy else { return }
        busy = true
        issue = nil
        let row = row, request = request
        let verify: @Sendable () throws -> Void = {
            guard try request.read().contains(row) else { throw UI.stale }
        }
        Task {
            defer { busy = false }
            do {
                if let key {
                    guard let entry = model.materialEntry(key) else { throw UI.unavailable }
                    try await Task.detached {
                        try verify()
                        try input.check()
                        try MeetingBook.verify(entry)
                    }.value
                    try request.check()
                    guard let current = model.materialEntry(key), CitationDocument(entry: entry).matches(current),
                          model.markdownNotices[key.library] == nil, model.canSwitchEditor else { throw UI.stale }
                    try model.revealPlan(PlanItem(title: current.doc.title, key: key))
                    dismiss()
                } else {
                    book = try await input.save(row, library: library, folder: folder, model: model, verify: verify)
                }
            } catch {
                MeetingPolicy.log.warning("Stopped meeting note operation")
                issue = UI.unavailable.message
                await reload()
            }
        }
    }
}
