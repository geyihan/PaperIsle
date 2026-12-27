import Foundation
import IsleCore
import IsleStorage
import OSLog

/// The registry stores an occurrence identifier, not a calendar date. Only
/// the saved document's edition can be dated and ordered without EventKit.
struct MeetingBriefSource: Identifiable, Sendable {
    let occurrence: String
    let projectIDs: Set<String>
    let citation: CitationDocument
    let decisions: [MeetingBriefDecision]
    var id: EntryKey { citation.id }
    var title: String { citation.entry.doc.title }
    var modified: Date { citation.entry.doc.modified }
}

/// Charge the text that a selected read will materialize, including any
/// extracted attachment segments. A partial briefing would hide omissions.
enum MeetingBriefSourceBudget {
    static let batch = CitationPolicy.maxBytes
    static let oversized = Problem("所选范围的纪要与附件文字超过 \(batch / Policy.mebibyte) MiB，请缩小项目范围后重试。")

    static func reserve(_ entry: Entry, remaining: inout Int) throws {
        func consume(_ size: Int?) throws {
            guard let size, size <= remaining else { throw oversized }
            remaining -= size
        }
        guard entry.doc.sources.count <= Policy.maxFiles else { throw oversized }
        try consume(entry.doc.title.utf8.count)
        try consume(CitationReview.cost(entry, file: nil))
        for file in entry.doc.sources {
            try Task.checkCancellation()
            try consume(file.name.utf8.count)
            try consume(file.digest.utf8.count)
            try consume(CitationReview.cost(entry, file: file))
        }
    }
}

struct MeetingBriefSourceIndex: Sendable {
    private let book: MeetingBook
    private let ledger: MeetingActionLedger
    let excluded: Set<EntryKey>
    private(set) var rows = [MeetingBriefSource]()
    private(set) var remainingBytes = MeetingBriefSourceBudget.batch
    private(set) var consultedDrafts = false

    /// A materials-only request needs the exclusion set, never the notes'
    /// contents. Include reservations and orphaned action bindings as well.
    init(home: URL) throws {
        try Task.checkCancellation()
        book = try MeetingBook(home: home)
        ledger = try MeetingActionLedger(home: home)
        excluded = book.briefBindings().registered.union(ledger.rows.map(\.key))
        try check()
    }

    /// Callers check the mount grant before this background read and recheck
    /// the plan, receipts and selected document editions at each handoff.
    init(home: URL, customer: OmniCustomerScope, catalog: OmniCatalog, work: PlanWorkScope,
         documents: [String: [EntryKey]], items: [PlanItem], links: [TaskLink], lastSync: Date?,
         shelves: [Shelf], blocked: Set<UUID>, omitting occurrence: String? = nil,
         checkAccess: @Sendable () throws -> Void = {}) throws {
        try customer.validate()
        guard occurrence.map(LibraryFormat.validDigest) ?? true else { throw MeetingNotePolicy.unavailable }
        try checkAccess()
        try CustomerWorkbenchDocuments.validate(documents: documents, shelves: shelves, indexes: [:])
        try self.init(home: home)
        let saved = book.briefBindings().saved.filter { $0.value != occurrence }
        let ownership = try MeetingBriefSourceOwnership(saved: saved, ledger: ledger, customer: customer,
            catalog: catalog, work: work, documents: documents, items: items, links: links, lastSync: lastSync)
        guard !ownership.projects.isEmpty else { return }
        let drafts = try DraftStore.load(home: home)
        // An empty result may depend on the last pending draft.
        consultedDrafts = true
        let pending = Set(drafts.items.map { EntryKey(library: $0.libraryID, document: $0.documentID) })
        for shelf in shelves where !blocked.contains(shelf.id) && shelf.mode != .example {
            try Task.checkCancellation()
            guard shelf.library.root.isFileURL else { throw CitationPolicy.invalid }
            var selected = [UUID: CitationDocument]()
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                let key = EntryKey(library: shelf.id, document: doc.id)
                guard ownership.projects[key] != nil, !pending.contains(key) else { continue }
                let citation = CitationDocument(entry: Entry(library: shelf.library, mode: shelf.mode, doc: doc))
                guard citation.stable else { continue }
                try MeetingBriefSourceBudget.reserve(citation.entry, remaining: &remainingBytes)
                selected[doc.id] = citation
            }
            guard !selected.isEmpty else { continue }
            try checkAccess()
            let disk: Library
            do {
                disk = try LibraryStore.loadSelection(at: shelf.library.root, ids: Set(selected.keys),
                                                      expectedLibraryID: shelf.id)
            } catch {
                try Task.checkCancellation()
                try checkAccess()
                MeetingPolicy.log.warning("Skipped inaccessible meeting brief library")
                continue
            }
            try checkAccess()
            guard disk.id == shelf.id, disk.revision == shelf.library.revision else { continue }
            for doc in disk.documents {
                try Task.checkCancellation()
                guard let citation = selected[doc.id], let occurrence = saved[citation.id],
                      let projects = ownership.projects[citation.id],
                      citation.matches(Entry(library: disk, mode: shelf.mode, doc: doc)) else { continue }
                do {
                    try PlanPolicy.validateDate(doc.modified)
                    try LibraryFormat.validateName(doc.title)
                    guard try ownership.verified(citation.entry) else { continue }
                } catch is Problem {
                    MeetingPolicy.log.warning("Skipped invalid meeting brief source")
                    continue
                }
                let decisions = try MeetingBriefSourceExtractor.decisions(in: doc.body)
                rows.append(MeetingBriefSource(occurrence: occurrence, projectIDs: projects,
                                                citation: citation, decisions: decisions))
            }
        }
        rows.sort { lhs, rhs in
            lhs.modified == rhs.modified ? lhs.occurrence < rhs.occurrence : lhs.modified > rhs.modified
        }
        try drafts.verifyArchiveSnapshot(in: home)
        try check()
        try checkAccess()
        let count = rows.count
        MeetingPolicy.log.debug("Verified meeting brief sources, count \(count, privacy: .public)")
    }

    func check() throws {
        try Task.checkCancellation()
        try book.check()
        try ledger.check()
    }

    /// The project view also covers projects at the root, where there is no
    /// customer folder. Use this exact registry edition for both allowlisting
    /// saved notes and rejecting reservations from the ordinary material list.
    func projectBindings() throws -> (saved: [EntryKey: String], actions: [MeetingActionBinding]) {
        try check()
        return (book.briefBindings().saved, ledger.rows)
    }
}
