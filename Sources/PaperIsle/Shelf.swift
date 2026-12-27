import Foundation
import Darwin
import IsleCore

enum AccessMode: String, Codable {
    case local, readOnly, editor, example

    var writable: Bool { self == .local || self == .editor }
    var label: String {
        switch self {
        case .example: return "示例 · 只读"
        case .local: return "个人"
        case .editor: return "可编辑"
        case .readOnly: return "只读"
        }
    }
}

struct Mount: Codable, Identifiable, Hashable {
    let id: UUID
    let path: String
    var mode: AccessMode
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}
struct Shelf: Identifiable, Sendable {
    var library: Library
    var mode: AccessMode
    var id: UUID { library.id }
    var displayName: String {
        switch mode {
        case .readOnly: return library.root.lastPathComponent
        case .editor: return library.name
        case .local, .example: return library.name
        }
    }
    var badge: String? {
        switch mode {
        case .readOnly: return "只读"
        case .example: return "示例"
        case .local, .editor: return nil
        }
    }
    var mount: Mount { Mount(id: id, path: library.root.path, mode: mode) }
}

struct EntryKey: Codable, Hashable, Sendable {
    let library: UUID
    let document: UUID
    var link: String { Policy.documentLink(library: library, document: document) }
}
struct Entry: Identifiable, Sendable {
    let library: Library
    let mode: AccessMode
    let doc: Document
    var id: EntryKey { .init(library: library.id, document: doc.id) }
    var libraryName: String { Shelf(library: library, mode: mode).displayName }

    func listPreview(for query: String, in scope: Scope) -> String {
        let text = excerpt(for: query)
        guard scope.libraryID != library.id, mode == .readOnly || mode == .editor else { return text }
        return libraryName + " · " + text
    }

    func excerpt(for query: String) -> String {
        let q = query.clean
        let candidate: String
        if !q.isEmpty, let r = doc.body.range(of: q, options: .caseInsensitive) {
            let start = doc.body.index(r.lowerBound, offsetBy: -Desktop.contextLength, limitedBy: doc.body.startIndex) ?? doc.body.startIndex
            candidate = String(doc.body[start...].prefix(Desktop.summaryLength))
        } else if !q.isEmpty, let hit = doc.sources.lazy.flatMap(\.segments).first(where: { $0.text.localizedCaseInsensitiveContains(q) }) {
            candidate = hit.locator + " · " + hit.text
        } else if !doc.body.isEmpty {
            candidate = doc.body
        } else {
            candidate = doc.sources.first?.segments.first?.text ?? doc.sources.first?.name ?? ""
        }
        return candidate.prefix(Desktop.summaryLength).replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "\n", with: " ").clean
    }
}

enum Scope: Hashable, Codable, Sendable {
    case all, saved, library(UUID), folder(UUID, UUID), smart(UUID)
    var libraryID: UUID? {
        switch self {
        case let .library(id), let .folder(id, _): return id
        case .all, .saved, .smart: return nil
        }
    }
    var folderID: UUID? {
        if case let .folder(_, id) = self { return id }
        return nil
    }
    static func place(_ libraryID: UUID, _ folderID: UUID?) -> Self {
        folderID.map { .folder(libraryID, $0) } ?? .library(libraryID)
    }
}
struct LocalState: Codable {
    var mounts: [Mount] = []
    var favorites: Set<EntryKey> = []
    var last: EntryKey?
    var examples = true
    var serif = false
    var focusSerif: Bool?
    var appearance: MistAppearance?
    var extensions: ExtensionPreferences?
    var lastFocus: Bool?
    var writingTabs: EditorWorkspace?
    var prefersFocus: Bool { lastFocus ?? ReadingPolicy.defaultFocus }
    var lastBrowse: Scope?
    var lastSurface: BrowserSurface?
    @FolderHomeFlag var lastFolderHome: Bool? = nil
    var folderViews: FolderViewPreferences?
    var placeIcons: PlaceIconPreferences?
    var homeSections: LibraryHomePreferences?
    var visits: [RecentVisit]?
    var pinnedDocuments: [EntryKey]?
    var searches: [SavedSearch]?
    var order: LibraryOrder?
    var pinned: [Scope]?
    var openFolders: Set<Scope>?
    var rules: [SmartRule]?
    var shortcuts: Set<FolderShortcut>?
    var presentation: LibraryViewMode?
    var baselines: [LibraryBaseline]?
    var size = ReadingSize.regular

    /// A previously unavailable path can be mounted again after the user replaces its library.
    mutating func register(_ shelf: Shelf) throws {
        guard shelf.mode == .readOnly || shelf.mode == .editor else { throw Problem("无法挂载此类知识库。") }
        let remaining = mounts.filter { $0.id != shelf.id && $0.path != shelf.library.root.path }
        guard remaining.count < Desktop.maxMounts else { throw Problem("挂载数量已达上限。") }
        let retained = Set(remaining.map(\.id))
        for previous in mounts where previous.id != shelf.id && !retained.contains(previous.id) {
            forgetPlaceIcons(library: previous.id)
        }
        mounts = remaining + [shelf.mount]
        baselines?.removeAll { !retained.contains($0.libraryID) }
        if shelf.mode == .readOnly {
            baselines = (baselines ?? []) + [LibraryBaseline(shelf.library)]
        }
    }

    /// The first window only needs presentation. Leave mounts, extensions and
    /// document state to the normal, fully validated background load.
    private struct LaunchSettings: Decodable {
        let appearance: MistAppearance?
    }

    static func launchAppearance(from url: URL) throws -> MistAppearance? {
        guard let data = try settingsData(from: url) else { return .firstRun }
        // Existing settings without this key predate the plain theme.
        return try JSONDecoder().decode(LaunchSettings.self, from: data).appearance
    }

    private static func settingsData(from url: URL) throws -> Data? {
        let invalid = Problem("本机设置文件异常。")
        guard url.isFileURL, !url.path.contains("\0") else { throw invalid }
        // Only a missing file means first run. Check and read the same regular
        // file, even if an atomic save replaces the path while opening it.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= .zero else {
            if errno == ENOENT { return nil }
            throw invalid
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == .zero, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > .zero, info.st_size <= Desktop.maxSettings,
              let data = try handle.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw invalid }
        return data
    }

    static func read(from url: URL = Desktop.settings) throws -> Self {
        try decodedSettings(settingsData(from: url))
    }

    static func decodedSettings(_ data: Data?) throws -> Self {
        guard let data else { return Self(appearance: .firstRun) }
        guard !data.isEmpty, data.count <= Desktop.maxSettings else { throw SettingsWriteLease.unavailable }
        let state = try JSONDecoder().decode(Self.self, from: data)
        guard state.mounts.count <= Desktop.maxMounts,
              state.mounts.allSatisfy({ $0.path.hasPrefix("/") && !$0.path.contains("\0") && [.readOnly, .editor].contains($0.mode) }),
              Set(state.mounts.map(\.id)).count == state.mounts.count else {
            throw Problem("本机挂载记录有误，未加载外部知识库。")
        }
        guard (state.baselines?.count ?? 0) <= Desktop.maxMounts,
              Set((state.baselines ?? []).map(\.libraryID)).count == (state.baselines?.count ?? 0),
              Set((state.baselines ?? []).map(\.libraryID)).isSubset(of: Set(state.mounts.map(\.id))),
              Set((state.rules ?? []).map(\.id)).count == (state.rules?.count ?? 0),
              (state.pinned ?? []).allSatisfy({ $0.folderID != nil }),
              Set(state.pinned ?? []).count == (state.pinned?.count ?? 0) else {
            throw Problem("目录设置无效。")
        }
        for rule in state.rules ?? [] { try rule.validate() }
        try state.validateDiscovery()
        return state
    }

    func save(to url: URL = Desktop.settings, checking prior: ExtensionPreferences? = nil,
              validate: ((Data?) throws -> Void)? = nil) throws {
        let encoder = JSONEncoder()
        var bytes = try encoder.encode(self)
        if bytes.count > Desktop.maxSettings && openFolders != nil {
            var smaller = self
            smaller.openFolders = nil
            bytes = try encoder.encode(smaller)
        }
        guard bytes.count <= Desktop.maxSettings else { throw Problem("本机设置超过容量上限。") }
        // Stage with owner-only permissions under the same lease used by
        // writers that depend on the current mount and extension settings.
        try SettingsWriteLease.save(bytes, to: url) { baseline in
            try prior?.checkOmniSettings(in: baseline)
            try validate?(baseline)
        }
    }
}

enum ReadingSize: Int, Codable, CaseIterable {
    case small = 14, regular = 16, large = 18, extraLarge = 20
}

struct CatalogueResult: Sendable {
    var entries = [Entry]()
    var matches = [EntryKey: SearchHit]()
}

enum Catalogue {
    static func entries(shelves: [Shelf], state: LocalState, scope: Scope, query: String,
                        filter: LibraryFilter = .init(), candidates: Set<EntryKey>? = nil) -> [Entry] {
        guard let parsed = try? AdvancedQuery(query) else { return [] }
        return evaluate(shelves: shelves, state: state, scope: scope, query: parsed,
                        filter: filter, candidates: candidates, relevance: false).entries
    }

    static func evaluate(shelves: [Shelf], state: LocalState, scope: Scope, query: AdvancedQuery,
                         filter: LibraryFilter = .init(), candidates: Set<EntryKey>? = nil,
                         relevance: Bool = true, recognized: OCRIndex = .init()) -> CatalogueResult {
        var lookup = OCRLookup(recognized)
        var result = CatalogueResult()
        let rule: SmartRule?
        if case .smart(let id) = scope {
            guard let match = state.rules?.first(where: { $0.id == id }) else { return .init() }
            rule = match
        } else { rule = nil }
        let now = Date()
        for shelf in shelves {
            if Task.isCancelled { return .init() }
            if let id = scope.libraryID, shelf.id != id { continue }
            if let folder = scope.folderID, !shelf.library.folders.contains(where: { $0.id == folder }) { continue }
            let allowed = scope.folderID.map { shelf.library.descendantIDs(of: $0) }
            let evaluator = query.isEmpty ? nil : query.evaluator(for: shelf.library)
            for doc in shelf.library.documents {
                if Task.isCancelled { return .init() }
                if let allowed {
                    guard let id = doc.folderID, allowed.contains(id) else { continue }
                }
                if !filter.recursive, scope.libraryID != nil, doc.folderID != scope.folderID { continue }
                let entry = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                // SQLite contains only native text. Keep OCR candidates for the exact evaluator.
                if let candidates, !candidates.contains(entry.id), !recognized.hasPages(doc) { continue }
                if scope == .saved && !state.favorites.contains(entry.id) { continue }
                guard filter.includes(doc) else { continue }
                var ruleTarget: SearchHit?
                if let rule {
                    guard rule.includesMetadata(entry, now: now) else { continue }
                    if !doc.matches(rule.query) {
                        guard let hit = AdvancedQuery.Evaluator.recognized(rule.query, doc, lookup: &lookup) else { continue }
                        ruleTarget = hit
                    }
                }
                if let evaluator {
                    guard let match = evaluator.match(entry, recognized: &lookup) else { continue }
                    result.matches[entry.id] = match.term.isEmpty ? ruleTarget ?? match : match
                } else if let ruleTarget { result.matches[entry.id] = ruleTarget }
                result.entries.append(entry)
            }
        }
        let scores = result.matches
        let order = state.order ?? .latest
        result.entries.sort {
            if $0.mode != $1.mode && ($0.mode == .example || $1.mode == .example) { return $1.mode == .example }
            if relevance, let a = scores[$0.id], let b = scores[$1.id], a.score != b.score { return a.score > b.score }
            return order.precedes($0, $1)
        }
        return result
    }
}
