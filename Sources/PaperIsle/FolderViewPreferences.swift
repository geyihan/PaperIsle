import Foundation
import OSLog

enum FolderViewMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case cards, list

    var id: Self { self }
    var title: String {
        switch self {
        case .cards: "卡片"
        case .list: "列表"
        }
    }
}

// Keep the last surface compatible with older versions. A missing or damaged
// hint only changes where the browser reopens, never which libraries load.
@propertyWrapper
struct FolderHomeFlag: Codable {
    var wrappedValue: Bool?
    init(wrappedValue: Bool?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) { wrappedValue = try? decoder.singleValueContainer().decode(Bool.self) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension KeyedDecodingContainer {
    func decode(_ type: FolderHomeFlag.Type, forKey key: Key) throws -> FolderHomeFlag {
        try decodeIfPresent(type, forKey: key) ?? FolderHomeFlag(wrappedValue: nil)
    }
}

struct FolderViewPreferences: Codable, Equatable, Sendable {
    static let limit = 512
    static let defaultView = FolderViewMode.cards

    private struct Item: Codable, Equatable, Sendable {
        let scope: Scope
        var view = FolderViewPreferences.defaultView
        // Nil follows future changes to library order, even after a view switch.
        var order: LibraryOrder?
        var isDefault: Bool { view == FolderViewPreferences.defaultView && order == nil }
    }

    private var items = [Item]()
    var isEmpty: Bool { items.isEmpty }

    init() {}

    init(from decoder: Decoder) {
        guard var rows = try? decoder.unkeyedContainer(), let count = rows.count, count <= Self.limit else {
            Desktop.log.warning("Ignored invalid folder view preferences")
            return
        }
        var seen = Set<Scope>()
        for _ in .zero..<count {
            // Consume the whole element before decoding it so one unknown enum
            // or incomplete folder identity cannot hide the next valid record.
            guard let decoder = try? rows.superDecoder(), let item = try? Item(from: decoder),
                  item.scope.libraryID != nil, !item.isDefault, seen.insert(item.scope).inserted else { continue }
            items.append(item)
        }
        if items.count != count { Desktop.log.warning("Skipped invalid or duplicate folder view entries") }
    }

    func encode(to encoder: Encoder) throws { try items.encode(to: encoder) }

    func view(in scope: Scope) -> FolderViewMode {
        items.first { $0.scope == scope }?.view ?? Self.defaultView
    }

    func order(in scope: Scope) -> LibraryOrder? {
        items.first { $0.scope == scope }?.order
    }

    mutating func setView(_ value: FolderViewMode, in scope: Scope) {
        edit(scope) { $0.view = value }
    }

    mutating func setOrder(_ value: LibraryOrder, in scope: Scope) {
        edit(scope) { $0.order = value }
    }

    mutating func remove(library: UUID) {
        items.removeAll { $0.scope.libraryID == library }
    }

    private mutating func edit(_ scope: Scope, _ change: (inout Item) -> Void) {
        guard scope.libraryID != nil else { return }
        let previous = items.first { $0.scope == scope }
        var next = previous ?? Item(scope: scope)
        change(&next)
        guard next != previous else { return }
        items.removeAll { $0.scope == scope }
        if !next.isDefault { items.insert(next, at: items.startIndex) }
        if items.count > Self.limit { items.removeLast() }
    }
}

extension LocalState {
    func folderView(in scope: Scope) -> FolderViewMode {
        folderViews?.view(in: scope) ?? FolderViewPreferences.defaultView
    }

    func folderOrder(in scope: Scope) -> LibraryOrder {
        folderViews?.order(in: scope) ?? order ?? .latest
    }

    mutating func forgetFolderViews(library: UUID) {
        folderViews?.remove(library: library)
        if folderViews?.isEmpty == true { folderViews = nil }
        forgetPlaceIcons(library: library)
    }
}

extension Workspace {
    func folderView(in scope: Scope) -> FolderViewMode {
        local.folderView(in: scope)
    }

    func folderOrder(in scope: Scope) -> LibraryOrder {
        local.folderOrder(in: scope)
    }

    func setFolderView(_ value: FolderViewMode, in scope: Scope) {
        updateFolderPreferences(in: scope) { $0.setView(value, in: scope) }
    }

    func setFolderOrder(_ value: LibraryOrder, in scope: Scope) {
        if updateFolderPreferences(in: scope, { $0.setOrder(value, in: scope) }) {
            reloadFolderOrder(in: scope)
        }
    }

    @discardableResult
    private func updateFolderPreferences(in scope: Scope, _ change: (inout FolderViewPreferences) -> Void) -> Bool {
        guard let id = scope.libraryID, let index = indexes[id],
              scope.folderID.map({ index.byID[$0] != nil }) ?? true else {
            Desktop.log.warning("Skipped view preference for an unavailable folder")
            return false
        }
        let current = local.folderViews ?? FolderViewPreferences()
        var next = current
        change(&next)
        guard next != current else { return false }
        let saved = next.isEmpty ? nil : next
        update { $0.folderViews = saved }
        guard local.folderViews == saved else { return false }
        Desktop.log.info("Updated local folder view preferences")
        return true
    }
}
