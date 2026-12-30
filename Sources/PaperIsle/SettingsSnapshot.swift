import Foundation
import IsleCore

/// The safe snapshot contract is intentionally smaller than LocalState. It is
/// suitable for support bundles and moving presentation preferences between
/// installations without exposing libraries, documents or grants.
enum SettingsSnapshotPolicy {
    static let schemaVersion = 1
    static let maxBytes = 1 * 1024 * 1024
    static let rootKeys: Set<String> = ["schemaVersion", "general", "appearance", "navigation"]

    enum Message {
        static let empty = "安全快照为空。"
        static let tooLarge = "安全快照超过容量上限。"
        static let invalidJSON = "安全快照不是有效 JSON。"
        static let invalidRoot = "安全快照必须是 JSON 对象。"
        static let unknownField = "安全快照包含不支持的字段。"
        static let unsupportedVersion = "安全快照版本不受支持。"
        static let invalidContent = "安全快照内容无效。"
        static let failedValidation = "安全快照未通过设置校验。"
        static let settingsLoading = "本机设置尚未加载完成。"
        static let workspaceBusyExport = "工作区正忙，暂不能导出安全快照。"
        static let workspaceBusyPreview = "工作区正忙，暂不能校验安全快照。"
        static let workspaceBusyApply = "工作区正忙，暂不能导入安全快照。"
    }

    enum Section: String, CaseIterable, Codable, Sendable {
        case general, appearance, navigation
        var title: String {
            switch self {
            case .general: "通用"
            case .appearance: "外观"
            case .navigation: "浏览"
            }
        }
    }
}

struct SettingsSnapshotPreview: Equatable, Sendable {
    let changedSections: [SettingsSnapshotPolicy.Section]

    var changedCount: Int { changedSections.count }
    var isEmpty: Bool { changedSections.isEmpty }
}

struct SettingsSnapshot: Codable, Equatable {
    let schemaVersion: Int
    let general: General
    let appearance: Appearance
    let navigation: Navigation

    struct General: Codable, Equatable {
        let examples: Bool
        let serif: Bool
        let focusSerif: Bool?
        let lastFocus: Bool?
        let size: ReadingSize
    }

    struct Appearance: Codable, Equatable {
        let value: MistAppearance?
    }

    struct Navigation: Codable, Equatable {
        let lastBrowse: Scope?
        let lastSurface: BrowserSurface?
        let lastFolderHome: Bool?
        let folderViews: FolderViewPreferences?
        let placeIcons: PlaceIconPreferences?
        let homeSections: LibraryHomePreferences?
        let order: LibraryOrder?
        let pinned: [Scope]?
        let openFolders: [Scope]?
        let presentation: LibraryViewMode?
    }

    init(state: LocalState) {
        schemaVersion = SettingsSnapshotPolicy.schemaVersion
        general = General(examples: state.examples, serif: state.serif, focusSerif: state.focusSerif,
                          lastFocus: state.lastFocus, size: state.size)
        appearance = Appearance(value: state.appearance)
        let folders = state.openFolders.map { values in
            values.sorted { String(describing: $0) < String(describing: $1) }
        }
        navigation = Navigation(lastBrowse: state.lastBrowse, lastSurface: state.lastSurface,
                                lastFolderHome: state.lastFolderHome, folderViews: state.folderViews,
                                placeIcons: state.placeIcons, homeSections: state.homeSections,
                                order: state.order, pinned: state.pinned, openFolders: folders,
                                presentation: state.presentation)
    }

    func applying(to state: LocalState) -> LocalState {
        var next = state
        next.examples = general.examples
        next.serif = general.serif
        next.focusSerif = general.focusSerif
        next.lastFocus = general.lastFocus
        next.size = general.size
        next.appearance = appearance.value
        next.lastBrowse = navigation.lastBrowse
        next.lastSurface = navigation.lastSurface
        next.lastFolderHome = navigation.lastFolderHome
        next.folderViews = navigation.folderViews
        next.placeIcons = navigation.placeIcons
        next.homeSections = navigation.homeSections
        next.order = navigation.order
        next.pinned = navigation.pinned
        next.openFolders = navigation.openFolders.map(Set.init)
        next.presentation = navigation.presentation
        return next
    }

    func preview(against state: LocalState) -> SettingsSnapshotPreview {
        let current = SettingsSnapshot(state: state)
        var changed = [SettingsSnapshotPolicy.Section]()
        if general != current.general { changed.append(.general) }
        if appearance != current.appearance { changed.append(.appearance) }
        if navigation != current.navigation { changed.append(.navigation) }
        return SettingsSnapshotPreview(changedSections: changed)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= SettingsSnapshotPolicy.maxBytes else {
            throw Problem(SettingsSnapshotPolicy.Message.tooLarge)
        }
        return data
    }

    static func decodeValidated(_ data: Data, against state: LocalState = LocalState()) throws -> Self {
        guard !data.isEmpty else { throw Problem(SettingsSnapshotPolicy.Message.empty) }
        guard data.count <= SettingsSnapshotPolicy.maxBytes else {
            throw Problem(SettingsSnapshotPolicy.Message.tooLarge)
        }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
        catch { throw Problem(SettingsSnapshotPolicy.Message.invalidJSON) }
        guard let fields = object as? [String: Any] else {
            throw Problem(SettingsSnapshotPolicy.Message.invalidRoot)
        }
        let unknown = Set(fields.keys).subtracting(SettingsSnapshotPolicy.rootKeys)
        guard unknown.isEmpty else { throw Problem(SettingsSnapshotPolicy.Message.unknownField) }
        guard let version = fields["schemaVersion"] as? NSNumber,
              String(cString: version.objCType) != "c",
              version.intValue == SettingsSnapshotPolicy.schemaVersion,
              version.doubleValue == Double(SettingsSnapshotPolicy.schemaVersion) else {
            throw Problem(SettingsSnapshotPolicy.Message.unsupportedVersion)
        }
        let snapshot: Self
        do { snapshot = try JSONDecoder().decode(Self.self, from: data) }
        catch { throw Problem(SettingsSnapshotPolicy.Message.invalidContent) }
        guard snapshot.schemaVersion == SettingsSnapshotPolicy.schemaVersion else {
            throw Problem(SettingsSnapshotPolicy.Message.unsupportedVersion)
        }
        let candidate = snapshot.applying(to: state)
        do {
            let bytes = try JSONEncoder().encode(candidate)
            _ = try LocalState.decodedSettings(bytes)
        } catch {
            throw Problem(SettingsSnapshotPolicy.Message.failedValidation)
        }
        return snapshot
    }
}
