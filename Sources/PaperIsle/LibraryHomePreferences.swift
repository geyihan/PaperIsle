import Foundation
import IsleCore
import OSLog

enum LibraryHomeSection: String, CaseIterable, Codable, Identifiable, Sendable {
    case folders, recent, favorites
    var id: Self { self }

    func available(in mode: AccessMode) -> Bool { self != .recent || mode.writable }
}

/// Persist only differences from the default. A malformed preference must not
/// prevent a valid set of mounts, favorites or drafts from loading.
struct LibraryHomePreferences: Codable, Equatable, Sendable {
    static let limit = 64
    private struct Record: Codable, Equatable, Sendable {
        let library: UUID
        let hidden: [LibraryHomeSection]
    }

    private var records = [Record]()
    var isEmpty: Bool { records.isEmpty }

    init() {}

    init(from decoder: Decoder) throws {
        guard var list = try? decoder.unkeyedContainer(), let count = list.count, count <= Self.limit else {
            Desktop.log.warning("Ignored malformed home section preferences")
            return
        }
        var seen = Set<UUID>()
        for _ in .zero..<count {
            guard let decoder = try? list.superDecoder(), let record = try? Record(from: decoder),
                  !record.hidden.isEmpty, record.hidden.count <= LibraryHomeSection.allCases.count,
                  Set(record.hidden).count == record.hidden.count, seen.insert(record.library).inserted else { continue }
            records.append(record)
        }
        if records.count != count { Desktop.log.warning("Skipped invalid home section preferences") }
    }

    func encode(to encoder: Encoder) throws { try records.encode(to: encoder) }

    func shown(_ section: LibraryHomeSection, in library: UUID) -> Bool {
        records.first { $0.library == library }?.hidden.contains(section) != true
    }

    mutating func setShown(_ shown: Bool, section: LibraryHomeSection, in library: UUID) {
        guard shown != self.shown(section, in: library) else { return }
        let hidden = LibraryHomeSection.allCases.filter {
            $0 == section ? !shown : !self.shown($0, in: library)
        }
        records.removeAll { $0.library == library }
        guard !hidden.isEmpty else { return }
        records.insert(Record(library: library, hidden: hidden), at: records.startIndex)
        if records.count > Self.limit { records.removeLast() }
    }
}

extension LocalState {
    func homeVisible(_ section: LibraryHomeSection, in shelf: Shelf) -> Bool {
        section.available(in: shelf.mode) && homeSections?.shown(section, in: shelf.id) != false
    }

    mutating func setHomeVisible(_ shown: Bool, section: LibraryHomeSection, in shelf: Shelf) {
        guard section.available(in: shelf.mode) else { return }
        var preferences = homeSections ?? LibraryHomePreferences()
        preferences.setShown(shown, section: section, in: shelf.id)
        homeSections = preferences.isEmpty ? nil : preferences
    }
}

/// Count only valid links in this library. Sort articles only when opening a
/// section, rather than on every scroll, editor update or selection change.
struct LibraryHomeLinks {
    static let recentLimit = 10
    let shelf: Shelf
    let sections: [LibraryHomeSection]
    let folders: [LibraryFolder]
    let favorites: [Document]

    init(shelf: Shelf, index: LibraryIndex, state: LocalState) {
        self.shelf = shelf
        guard index.matches(shelf.library) else {
            sections = []
            folders = []
            favorites = []
            return
        }
        let pins = (state.pinned ?? []).compactMap { scope -> LibraryFolder? in
            guard scope.libraryID == shelf.id, let id = scope.folderID else { return nil }
            return index.byID[id]
        }
        let saved = state.favorites.isEmpty ? [] : shelf.library.documents.filter {
            state.favorites.contains(EntryKey(library: shelf.id, document: $0.id))
        }
        folders = pins
        favorites = saved
        sections = LibraryHomeSection.allCases.filter { section in
            guard state.homeVisible(section, in: shelf) else { return false }
            switch section {
            case .folders: return !pins.isEmpty
            case .favorites: return !saved.isEmpty
            case .recent: return !shelf.library.documents.isEmpty
            }
        }
    }

    func articles(in section: LibraryHomeSection) -> [Entry] {
        guard sections.contains(section), section != .folders else { return [] }
        let docs = section == .favorites ? favorites : shelf.library.documents
        let sorted = docs.map { Entry(library: shelf.library, mode: shelf.mode, doc: $0) }
            .sorted(by: LibraryOrder.latest.precedes)
        return section == .recent ? Array(sorted.prefix(Self.recentLimit)) : sorted
    }
}
