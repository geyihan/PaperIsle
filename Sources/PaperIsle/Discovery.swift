import Foundation
import OSLog
import IsleCore

enum DiscoveryPolicy {
    static let visits = 256
    static let pins = 512
    static let searches = 64
    static let nameBytes = Policy.maxName * MemoryLayout<Unicode.Scalar>.size
}

enum BrowserSurface: String, Codable, Sendable {
    case directory, home, recent, overview

    func accepts(_ scope: Scope?) -> Bool {
        switch self {
        case .directory: return true
        case .home: return scope?.libraryID != nil
        case .overview:
            if case .library = scope { return true }
            return false
        case .recent: return scope == .all
        }
    }
}

struct RecentVisit: Codable, Equatable, Sendable {
    let key: EntryKey
    let date: Date
    let count: Int
}

struct SavedSearch: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    let scope: Scope
    let query: String
    let filter: LibraryFilter

    func validate() throws {
        guard name.utf8.count <= DiscoveryPolicy.nameBytes,
              try name.checked("搜索名称", limit: Policy.maxName) == name else {
            throw Problem("请检查搜索名称的长度和首尾空格。")
        }
        let parsed = try AdvancedQuery(query)
        guard !parsed.isEmpty || filter.isRestricted || !filter.recursive,
              filter.recursive || scope.libraryID != nil else { throw Problem("搜索条件为空或目录范围无效。") }
        if let tag = filter.tag, try Organization.tags([tag]) != [tag] { throw Problem("搜索标签无效。") }
    }
}

extension LocalState {
    func validateDiscovery() throws {
        let history = visits ?? [], pins = pinnedDocuments ?? [], saved = searches ?? []
        guard history.count <= DiscoveryPolicy.visits, pins.count <= DiscoveryPolicy.pins,
              saved.count <= DiscoveryPolicy.searches, Set(history.map(\.key)).count == history.count,
              Set(pins).count == pins.count, Set(saved.map(\.id)).count == saved.count,
              history.allSatisfy({ $0.count > 0 && $0.date > .distantPast && $0.date < .distantFuture }),
              (lastSurface ?? .directory).accepts(lastBrowse) else { throw Problem("最近访问、置顶或搜索设置无效。") }
        for item in saved { try item.validate() }
        guard Set(saved.map { Organization.key($0.name) }).count == saved.count else {
            throw Problem("已有同名搜索。")
        }
    }

    mutating func recordVisit(_ key: EntryKey, at date: Date = Date()) {
        var history = visits ?? []
        let count = history.first { $0.key == key }?.count ?? 0
        history.removeAll { $0.key == key }
        history.insert(RecentVisit(key: key, date: date, count: count == .max ? count : count + 1), at: history.startIndex)
        visits = Array(history.prefix(DiscoveryPolicy.visits))
    }

    mutating func saveSearch(_ item: SavedSearch) throws {
        try item.validate()
        let retained = (searches ?? []).filter { $0.id != item.id }
        guard retained.count < DiscoveryPolicy.searches else { throw Problem("最多保存 \(DiscoveryPolicy.searches) 条搜索。") }
        guard !retained.contains(where: { Organization.key($0.name) == Organization.key(item.name) }) else {
            throw Problem("已有同名搜索。")
        }
        searches = retained + [item]
    }

    mutating func removeDiscoveryItems(where removed: (EntryKey) -> Bool) {
        pinnedDocuments?.removeAll(where: removed)
        visits?.removeAll { removed($0.key) }
    }
}

extension Workspace {
    var recentVisits: [RecentVisit] { local.visits ?? [] }
    var pinnedDocuments: [EntryKey] { local.pinnedDocuments ?? [] }
    var savedSearches: [SavedSearch] { local.searches ?? [] }
    var hasConditions: Bool { queryIssue != nil || !query.clean.isEmpty || filters != LibraryFilter() }
    var showingHome: Bool { surface == .home && scopedShelf != nil && !hasConditions }
    var showingRecent: Bool { surface == .recent && !hasConditions }

    func showRecent() { recentLibraryID = nil; setScope(.all, surface: .recent) }
    func showContents() { setScope(scope) }
    func showHome() {
        guard let id = scope.libraryID else { return }
        setScope(.library(id), surface: .home)
    }
    func showUnfiled() {
        guard let id = scope.libraryID else { return }
        setScope(.library(id))
        filters.kind = .root
    }

    func toggleDocumentPin(_ key: EntryKey) {
        var pins = pinnedDocuments
        if pins.contains(key) { pins.removeAll { $0 == key } }
        else {
            guard containsDocument(key) else { notify("文档暂不可用"); return }
            guard pins.count < DiscoveryPolicy.pins else { notify("最多置顶 \(DiscoveryPolicy.pins) 篇文档"); return }
            pins.insert(key, at: pins.startIndex)
        }
        update { $0.pinnedDocuments = pins }
    }

    func containsDocument(_ key: EntryKey) -> Bool {
        shelves.first(where: { $0.id == key.library })?.library.documents.contains { $0.id == key.document } == true
    }

    func clearVisits(libraryID: UUID? = nil) {
        update { state in state.visits?.removeAll { libraryID == nil || $0.key.library == libraryID } }
        Desktop.log.info("Cleared local reading visits, scoped: \(libraryID != nil, privacy: .public)")
    }

    func forgetVisit(_ key: EntryKey) { update { $0.visits?.removeAll { $0.key == key } } }

    func beginSearch(global: Bool = false) {
        guard !plannerHomeLocked else { return }
        if global {
            let previous = query
            setScope(.all)
            if !previous.isEmpty { query = previous }
        } else { showDirectory() }
        requestSearch = UUID()
    }

    func validateSearchScope(_ target: Scope) throws {
        if let library = target.libraryID {
            guard let index = indexes[library], target.folderID.map({ index.byID[$0] != nil }) ?? true else {
                throw Problem("此搜索的知识库或文件夹暂不可用。")
            }
        }
        if case .smart(let id) = target {
            guard let rule = local.rules?.first(where: { $0.id == id }),
                  rule.libraryID.map({ indexes[$0] != nil }) ?? true else {
                throw Problem("此搜索依赖的智能文件夹或知识库暂不可用。")
            }
        }
    }

    func applySearch(_ raw: String, in target: Scope, filter: LibraryFilter) throws {
        _ = try AdvancedQuery(raw)
        try validateSearchScope(target)
        setScope(target, filter: filter, text: raw.clean)
        panel = nil
    }

    func runSaved(_ item: SavedSearch) {
        do {
            try item.validate()
            try applySearch(item.query, in: item.scope, filter: item.filter)
        } catch { report(error) }
    }

    func removeSearch(_ id: UUID) { update { $0.searches?.removeAll { $0.id == id } } }
}
