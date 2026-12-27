import Foundation
import CryptoKit
import IsleCore
import OSLog

enum CitationPolicy {
    static let maxShelves = Desktop.maxMounts + [AccessMode.local, .example].count
    static let maxDocuments = Policy.maxTopics
    static let maxBytes = Policy.maxBatchBytes
    static let maxCitations = ClippingPolicy.maxItems
    static let invalid = Problem("核对范围或文档标识失效，请重新选择文档。")
    static let oversized = Problem("待核对的资料过多，请缩小目录范围或分批勾选笔记。")
    static let stale = Problem("引用笔记、原文或知识库已改变，请重新核对。")
}

/// Snapshot of one side of a link. This never goes into state files or logs.
/// The Markdown byte comparison matters for offsets: Swift String equality
/// alone cannot distinguish composed from decomposed Unicode.
struct CitationDocument: Sendable {
    let entry: Entry
    var id: EntryKey { entry.id }
    var stable: Bool {
        entry.library.pendingIdentities[id.document] == nil &&
        !entry.library.missingReferences.contains(id.document)
    }

    func matches(_ current: Entry) -> Bool {
        guard stable, CitationDocument(entry: current).stable,
              entry.library.root == current.library.root,
              ReadingRevision(entry) == ReadingRevision(current),
              entry.doc == current.doc,
              entry.doc.body.utf8.elementsEqual(current.doc.body.utf8),
              entry.doc.title.utf8.elementsEqual(current.doc.title.utf8) else { return false }
        return zip(entry.doc.sources, current.doc.sources).allSatisfy { old, new in
            old.name.utf8.elementsEqual(new.name.utf8) &&
            zip(old.segments, new.segments).allSatisfy { a, b in
                a.locator.utf8.elementsEqual(b.locator.utf8) && a.text.utf8.elementsEqual(b.text.utf8)
            }
        }
    }
}

struct CitationLink: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let note: EntryKey
        let location: Int
    }

    enum Resolution: Sendable {
        case available(CitationDocument)
        case unmounted, missing, outsideScope, unstable, selfReference
    }

    let note: CitationDocument
    let citation: NoteCitation
    let resolution: Resolution

    var id: ID { ID(note: note.id, location: citation.range.location) }
    var canEditNote: Bool { note.stable && note.entry.mode.writable }
}

/// The catalogue is the upper bound for both sides. Optional checkmarks
/// narrow which notes are scanned. They cannot pull an excluded source into
/// the result. Unavailable links retain only what the note already contains.
struct CitationIndex: Sendable {
    private(set) var parsed = [EntryKey: CitationCache.Note]()
    private(set) var scanned = 0
    let visible: Set<EntryKey>
    let inspected: Int
    let links: [CitationLink]
    private let offsets: [EntryKey: [Int]]

    func references(to source: EntryKey) -> [CitationLink] {
        (offsets[source] ?? []).map { links[$0] }
    }

    init(selection: SemanticSelection, checked: Set<EntryKey>? = nil, reusing cache: CitationCache? = nil,
         blocked: Set<UUID> = []) throws {
        try Task.checkCancellation()
        guard selection.shelves.count <= CitationPolicy.maxShelves else { throw CitationPolicy.oversized }
        if let checked {
            guard !checked.isEmpty else { throw CitationPolicy.invalid }
            guard checked.count <= CitationPolicy.maxDocuments else { throw CitationPolicy.oversized }
        }
        var inventory = [UUID: Set<UUID>]()
        for shelf in selection.shelves {
            try Task.checkCancellation()
            let library = shelf.library
            guard library.root.isFileURL, inventory[library.id] == nil,
                  library.documents.count <= Policy.maxTopics else { throw CitationPolicy.invalid }
            let keys = Set(library.documents.map(\.id))
            guard keys.count == library.documents.count else { throw CitationPolicy.invalid }
            inventory[library.id] = keys
        }

        let entries = try selection.entries()
        var positions = [EntryKey: Int]()
        var remaining = CitationPolicy.maxBytes
        var owners = [Int]()
        for (offset, entry) in entries.enumerated() {
            try Task.checkCancellation()
            positions[entry.id] = offset
            guard checked?.contains(entry.id) ?? true else { continue }
            let bytes = entry.doc.body.utf8.count
            guard bytes <= remaining, owners.count < CitationPolicy.maxDocuments else { throw CitationPolicy.oversized }
            remaining -= bytes
            owners.append(offset)
        }
        if let checked, checked.count != owners.count { throw CitationPolicy.invalid }

        visible = Set(positions.keys)
        func resolve(_ key: EntryKey, note: EntryKey) -> CitationLink.Resolution {
            guard !blocked.contains(key.library), !blocked.contains(note.library) else { return .unstable }
            guard key != note else { return .selfReference }
            guard let keys = inventory[key.library] else { return .unmounted }
            guard keys.contains(key.document) else { return .missing }
            guard let index = positions[key] else { return .outsideScope }
            let doc = CitationDocument(entry: entries[index])
            return doc.stable ? .available(doc) : .unstable
        }

        var values = [CitationLink]()
        var reverse = [EntryKey: [Int]]()
        for owner in owners {
            let note = CitationDocument(entry: entries[owner])
            let citations: [NoteCitation]
            if let cache {
                let version = CitationCache.Version(note.entry)
                if let prior = cache.notes[note.id], prior.version == version {
                    citations = prior.citations
                } else {
                    citations = try CitationScanner.scan(note.entry.doc.body)
                    scanned += 1
                }
                parsed[note.id] = CitationCache.Note(version: version, citations: citations)
            } else {
                citations = try CitationScanner.scan(note.entry.doc.body)
                scanned += 1
            }
            for citation in citations {
                try Task.checkCancellation()
                guard values.count < CitationPolicy.maxCitations else { throw CitationPolicy.oversized }
                reverse[citation.source, default: []].append(values.count)
                values.append(CitationLink(note: note, citation: citation, resolution: resolve(citation.source, note: note.id)))
            }
        }
        try Task.checkCancellation()
        inspected = owners.count
        links = values
        offsets = reverse
        Policy.logger.debug("Indexed citations, documents \(owners.count, privacy: .public), references \(values.count, privacy: .public)")
    }
}

/// Single, bounded working set. Never retain a Library, Entry, editor, permission
/// decision or file handle. The caller resolves every endpoint in the new selection.
struct CitationCache: Sendable {
    struct Version: Equatable, Sendable {
        let root: URL
        let mode: AccessMode
        let content: Data
        init(_ entry: Entry) {
            root = entry.library.root
            mode = entry.mode
            content = Data(SHA256.hash(data: Data(entry.doc.body.utf8)))
        }
    }
    struct Note: Sendable {
        let version: Version
        let citations: [NoteCitation]
    }
    struct Result: Sendable {
        let state: CitationFinding.State
        let passage: CitationFinding.Passage?
    }
    struct Group: Sendable {
        let version: Data
        let ids: [CitationLink.ID]
        let cost: Int
        let results: [Result]
    }
    var notes = [EntryKey: Note]()
    var sources = [EntryKey: Group]()
    var sourceVersions = [EntryKey: Data]()
    var reused = 0

    /// Unlike the subscription digest this covers extracted text and locations
    /// even if the original file digest did not change.
    static func sourceVersion(_ entry: Entry, budget: inout Int) throws -> Data? {
        // A checked note may point to many large, unchecked documents. Bound
        // the extra encoding pass independently of the full review budget.
        try Task.checkCancellation()
        guard entry.doc.sources.count <= Policy.maxFiles,
              var size = CitationReview.cost(entry, file: nil), size <= budget else { return nil }
        for file in entry.doc.sources {
            try Task.checkCancellation()
            guard let bytes = CitationReview.cost(entry, file: file),
                  bytes <= min(Policy.maxRecord, budget) - size else { return nil }
            size += bytes
        }
        budget -= size
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        hash.update(data: Data(entry.library.root.absoluteString.utf8))
        hash.update(data: Data(entry.mode.rawValue.utf8))
        hash.update(data: try encoder.encode(entry.doc))
        return Data(hash.finalize())
    }
}

struct CitationAnalysis: Sendable {
    let cache: CitationCache
    let findings: [CitationFinding]
    let scanned: Int
    let visible: Set<EntryKey>
    let changedSources: Set<EntryKey>

    init(selection: SemanticSelection, checked: Set<EntryKey>? = nil, prior: CitationCache,
         blocked: Set<UUID> = []) throws {
        let index = try CitationIndex(selection: selection, checked: checked, reusing: prior, blocked: blocked)
        var next = CitationCache(notes: index.parsed)
        findings = try CitationReview.run(index, prior: prior, next: &next)
        try Task.checkCancellation()
        visible = index.visible
        scanned = index.scanned
        changedSources = Set(next.sourceVersions.compactMap { key, value in
            guard let previous = prior.sourceVersions[key], previous != value else { return nil }
            return key
        })
        cache = next
        Policy.logger.debug("Maintenance parsed \(index.scanned, privacy: .public) notes, reused \(next.reused, privacy: .public) sources")
    }
}
