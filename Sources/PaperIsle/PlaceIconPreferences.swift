import Foundation
import IsleCore
import OSLog

private extension PlaceIconTarget {
    // A navigation scope and its matching shortcut must share a single entry.
    // Recent documents have their own shortcut even though they browse .all.
    var storageKey: Self {
        switch self {
        case .place(.all): .sidebar(.all)
        case .place(.saved): .sidebar(.saved)
        default: self
        }
    }
}

/// Only local overrides are stored. Missing keys follow the current library
/// metadata and appearance, including imported and read-only libraries.
struct PlaceIconPreferences: Codable, Equatable, Sendable {
    static let limit = 4_096

    private struct Item: Codable {
        let target: PlaceIconTarget
        let style: PlaceIconStyle
    }

    private var items: [PlaceIconTarget: PlaceIconStyle] = [:]
    var isEmpty: Bool { items.isEmpty }

    init() {}

    init(from decoder: Decoder) {
        guard var rows = try? decoder.unkeyedContainer(), let count = rows.count, count <= Self.limit else {
            Desktop.log.warning("Ignored malformed local icon preferences")
            return
        }
        for _ in .zero..<count {
            // Consume each record separately so an unknown symbol, invalid
            // colour or future target cannot hide another valid preference.
            guard let row = try? rows.superDecoder(), let item = try? Item(from: row),
                  !item.style.isEmpty, item.style.isValid else { continue }
            let key = item.target.storageKey
            if items[key] == nil { items[key] = item.style }
        }
        if items.count != count { Desktop.log.warning("Skipped invalid or duplicate local icon preferences") }
    }

    func encode(to encoder: Encoder) throws {
        var rows = encoder.unkeyedContainer()
        // Dictionary iteration is intentionally ordered for stable settings
        // snapshots and reproducible support exports.
        for (target, style) in items.sorted(by: { String(describing: $0.key) < String(describing: $1.key) }) {
            try rows.encode(Item(target: target, style: style))
        }
    }

    func style(in target: PlaceIconTarget) -> PlaceIconStyle {
        items[target.storageKey] ?? PlaceIconStyle()
    }

    mutating func set(_ style: PlaceIconStyle, in target: PlaceIconTarget) throws {
        guard style.isValid else { throw Problem("请选择可用的图标或有效的颜色。") }
        let key = target.storageKey
        guard style.isEmpty || items[key] != nil || items.count < Self.limit else {
            throw Problem("本机最多自定义 \(Self.limit) 个图标。恢复部分图标的默认外观后可继续添加。")
        }
        items[key] = style.isEmpty ? nil : style
    }

    mutating func remove(library: UUID) {
        items = items.filter { key, _ in
            guard case let .place(scope) = key else { return true }
            return scope.libraryID != library
        }
    }

    mutating func remove(rule: UUID) { items[.place(.smart(rule))] = nil }
}

extension LocalState {
    func placeIcon(in scope: Scope) -> PlaceIconStyle { placeIcon(in: .place(scope)) }

    func placeIcon(in target: PlaceIconTarget) -> PlaceIconStyle {
        placeIcons?.style(in: target) ?? PlaceIconStyle()
    }

    mutating func forgetPlaceIcons(library: UUID) {
        placeIcons?.remove(library: library)
        if placeIcons?.isEmpty == true { placeIcons = nil }
    }

    mutating func removeSmartRule(_ id: UUID) {
        rules?.removeAll { $0.id == id }
        placeIcons?.remove(rule: id)
        if placeIcons?.isEmpty == true { placeIcons = nil }
    }

    func updatedPlaceIcons(_ style: PlaceIconStyle, in target: PlaceIconTarget, shelves: [Shelf],
                           indexes: [UUID: LibraryIndex]) throws -> PlaceIconPreferences? {
        switch target {
        case .place(.smart(let id)):
            guard rules?.contains(where: { $0.id == id }) == true else {
                throw Problem("智能文件夹已移除，未保存图标。")
            }
        case .place(let scope) where scope.libraryID != nil:
            guard let id = scope.libraryID, let shelf = shelves.first(where: { $0.id == id }),
                  let index = indexes[id], index.matches(shelf.library),
                  scope.folderID.map({ index.byID[$0] != nil }) ?? true else {
                throw Problem("知识库或文件夹已变化，未保存图标。")
            }
        default: break
        }
        var next = placeIcons ?? PlaceIconPreferences()
        try next.set(style, in: target)
        let result = next.isEmpty ? nil : next
        // LocalState.save can omit expanded folders when space is scarce.
        // A cosmetic change should never displace another preference.
        if openFolders != nil && placeIcons != result {
            var candidate = self
            candidate.placeIcons = result
            guard try JSONEncoder().encode(candidate).count <= Desktop.maxSettings else {
                throw Problem("本机设置超过容量上限，未修改图标。")
            }
        }
        return result
    }
}

extension Workspace {
    func setPlaceIcon(_ style: PlaceIconStyle, in scope: Scope) throws {
        try setPlaceIcon(style, in: .place(scope))
    }

    func setPlaceIcon(_ style: PlaceIconStyle, in target: PlaceIconTarget) throws {
        do {
            let next = try local.updatedPlaceIcons(style, in: target, shelves: shelves, indexes: indexes)
            guard local.placeIcons != next else { return }
            update { $0.placeIcons = next }
            guard local.placeIcons == next else { throw Problem("无法保存本机图标，原设置已保留。") }
            Desktop.log.info("Updated local icon preference, reset: \(style.isEmpty, privacy: .public)")
        } catch {
            Desktop.log.warning("Rejected local icon change")
            throw error
        }
    }
}
