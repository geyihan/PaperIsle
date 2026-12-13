import Foundation
import IsleCore

/// Only the current snapshot supplies titles, paths and permissions. A visit is a local reference.
struct VisitedDocument: Identifiable, Sendable {
    let entry: Entry
    let visit: RecentVisit
    var id: EntryKey { entry.id }

    static func resolve(_ visits: [RecentVisit], in shelves: [Shelf]) -> [Self] {
        let wanted = Dictionary(grouping: visits, by: \.key.library)
        var matches = [EntryKey: Entry]()
        for shelf in shelves {
            guard let records = wanted[shelf.id] else { continue }
            let ids = Set(records.map(\.key.document))
            for doc in shelf.library.documents where ids.contains(doc.id) {
                let entry = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                matches[entry.id] = entry
            }
        }
        // Keep the most recent occurrence even when a legacy preference contains duplicates.
        return visits.filter { $0.count > 0 && $0.date > .distantPast && $0.date < .distantFuture }
            .sorted { $0.date > $1.date }
            .compactMap { visit in
                guard let entry = matches.removeValue(forKey: visit.key) else { return nil }
                return Self(entry: entry, visit: visit)
            }
    }
}

struct LibraryHomeData: Sendable {
    struct Lesson: Identifiable, Sendable {
        let number: Int
        let entry: Entry
        var id: EntryKey { entry.id }
        var introduction: String {
            let firstLine = entry.doc.body.split(whereSeparator: \.isNewline).first
            return firstLine.map { String($0.prefix(Desktop.summaryLength)).clean } ?? ""
        }
    }

    struct Chapter: Identifiable, Sendable {
        let folder: LibraryFolder
        let lessons: [Lesson]
        var id: UUID { folder.id }
    }

    // The bundled guide has its own reading order, independent of timestamps,
    // visits and pins. Other libraries, including namesakes, keep their home.
    private static func guide(for shelf: Shelf, entries: [Entry]) -> [Chapter] {
        guard shelf.mode == .example, !entries.isEmpty else { return [] }
        var grouped = Dictionary(grouping: entries, by: \.doc.folderID)
        var number = Int.zero
        let chapters = shelf.library.folders.compactMap { folder -> Chapter? in
            guard let rows = grouped.removeValue(forKey: folder.id) else { return nil }
            let lessons = rows.map { entry in
                number += 1
                return Lesson(number: number, entry: entry)
            }
            return Chapter(folder: folder, lessons: lessons)
        }
        // Preserve the standard view for an older sample with unfiled material.
        return grouped.isEmpty ? chapters : []
    }

    struct FrequentFolder: Identifiable, Sendable {
        let folder: LibraryFolder
        let pinned: Bool
        let count: Int
        var id: UUID { folder.id }
    }

    let recent: [VisitedDocument]
    let guide: [Chapter]
    let pinned: [Entry]
    let folders: [FrequentFolder]
    let latest: [Entry]
    let stale: [Entry]
    let unfiledCount: Int

    init(shelf: Shelf, visits: [RecentVisit], pins: [EntryKey], folderPins: [Scope], now: Date = Date()) {
        let library = shelf.library
        recent = VisitedDocument.resolve(visits, in: [shelf])
        folders = Self.frequentFolders(in: library, recent: recent, pins: folderPins)
        let entries = library.documents.map { Entry(library: library, mode: shelf.mode, doc: $0) }
        guide = Self.guide(for: shelf, entries: entries)
        var byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        pinned = pins.compactMap { byID.removeValue(forKey: $0) }
        unfiledCount = library.documents.lazy.filter(LibraryKind.root.accepts).count
        let updated = entries.sorted(by: LibraryOrder.latest.precedes)
        latest = Array(updated.prefix(BrowserLayout.homeLinks))
        // In newest-first order the overdue documents form a suffix. Use the smart folder
        // predicate, without repeating its calendar calculation for every document in a large library.
        var range = updated.indices
        while !range.isEmpty {
            let middle = range.lowerBound + range.count / 2
            if ModificationWindow.stale.includes(updated[middle].doc.modified, now: now) {
                range = range.lowerBound..<middle
            } else {
                range = (middle + 1)..<range.upperBound
            }
        }
        stale = Array(updated[range.lowerBound...].reversed())
    }

    private static func frequentFolders(in library: Library, recent: [VisitedDocument], pins: [Scope]) -> [FrequentFolder] {
        var totals = [UUID: Int]()
        var firstSeen = [UUID: Int]()
        for (index, item) in recent.enumerated() {
            guard let id = item.entry.doc.folderID else { continue }
            let (sum, overflow) = totals[id, default: 0].addingReportingOverflow(item.visit.count)
            totals[id] = overflow ? .max : sum
            if firstSeen[id] == nil { firstSeen[id] = index }
        }
        let fixed = pins.compactMap { $0.libraryID == library.id ? $0.folderID : nil }
        let candidates = Set(fixed).union(totals.keys)
        guard !candidates.isEmpty else { return [] }
        var available = [UUID: LibraryFolder]()
        for folder in library.folders where candidates.contains(folder.id) { available[folder.id] = folder }
        let ranked = totals.keys.sorted {
            if totals[$0] != totals[$1] { return totals[$0, default: 0] > totals[$1, default: 0] }
            return firstSeen[$0, default: .max] < firstSeen[$1, default: .max]
        }
        let pinned = Set(fixed)
        return (fixed + ranked).compactMap { id in
            guard let folder = available.removeValue(forKey: id) else { return nil }
            return FrequentFolder(folder: folder, pinned: pinned.contains(id), count: totals[id, default: 0])
        }
    }
}
