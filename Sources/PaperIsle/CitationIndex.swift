import Foundation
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
    let inspected: Int
    let links: [CitationLink]
    private let offsets: [EntryKey: [Int]]

    func references(to source: EntryKey) -> [CitationLink] {
        (offsets[source] ?? []).map { links[$0] }
    }

    init(selection: SemanticSelection, checked: Set<EntryKey>? = nil) throws {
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

        func resolve(_ key: EntryKey, note: EntryKey) -> CitationLink.Resolution {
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
            for citation in try CitationScanner.scan(note.entry.doc.body) {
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
