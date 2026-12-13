import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct DiscoveryTests {
    private let key = EntryKey(library: UUID(), document: UUID())

    @Test func oldPreferencesAndLocalDiscoveryRoundTrip() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let old = #"{"favorites":[],"serif":false,"mounts":[],"examples":true,"size":16}"#
        try Data(old.utf8).write(to: file)
        var state = try LocalState.read(from: file)
        #expect(state.searches == nil && state.visits == nil && state.pinnedDocuments == nil)
        state.lastBrowse = .library(key.library)
        state.lastSurface = .home
        state.recordVisit(key)
        state.pinnedDocuments = [key]
        let item = SavedSearch(name: "重点项目", scope: .folder(key.library, UUID()), query: "验收 -延期",
                               filter: .init(kind: .pdf, tag: "投产", recursive: false))
        try state.saveSearch(item)
        try state.save(to: file)
        let result = try LocalState.read(from: file)
        #expect(result.searches == [item])
        #expect(result.visits == state.visits)
        #expect(result.pinnedDocuments == [key])
        #expect(result.lastSurface == .home)
        #expect(result.lastBrowse == state.lastBrowse)
        state.pinnedDocuments = [key, key]
        try state.save(to: file)
        #expect(throws: Problem.self) { _ = try LocalState.read(from: file) }
    }

    @Test func visitsFollowExplicitOpenOrderAndStayBounded() {
        var state = LocalState()
        let copy = EntryKey(library: UUID(), document: key.document)
        state.recordVisit(key)
        state.recordVisit(copy)
        state.recordVisit(key)
        #expect(state.visits?.map(\.key) == [key, copy])
        #expect(state.visits?.map(\.count) == [2, 1])
        state.pinnedDocuments = [key, copy]
        state.removeDiscoveryItems { $0.library == key.library }
        #expect(state.visits?.map(\.key) == [copy])
        #expect(state.pinnedDocuments == [copy])
        for _ in 0..<DiscoveryPolicy.visits { state.recordVisit(.init(library: key.library, document: UUID())) }
        #expect(state.visits?.count == DiscoveryPolicy.visits)
        #expect(state.visits?.contains(where: { $0.key == copy }) == false)
        state.visits = [RecentVisit(key: key, date: .now, count: .max)]
        state.recordVisit(key)
        #expect(state.visits?.first?.count == Int.max)
    }

    @Test func rejectsInvalidLocalRecordsAndInconsistentSurface() throws {
        let item = RecentVisit(key: key, date: .now, count: 1)
        for values in [[item, item], [RecentVisit(key: key, date: .now, count: 0)],
                       [RecentVisit(key: key, date: .distantFuture, count: 1)]] {
            #expect(throws: Problem.self) { try LocalState(visits: values).validateDiscovery() }
        }
        #expect(throws: Problem.self) { try LocalState(lastBrowse: .all, lastSurface: .home).validateDiscovery() }
        #expect(throws: Problem.self) { try LocalState(lastBrowse: .saved, lastSurface: .recent).validateDiscovery() }
        try LocalState(lastBrowse: .all, lastSurface: .recent).validateDiscovery()
        let unknown = Data(#"{"favorites":[],"serif":false,"mounts":[],"examples":true,"size":16,"lastSurface":"typo"}"#.utf8)
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(LocalState.self, from: unknown) }
    }

    @Test func savedSearchValidatesBeforeChangingExistingList() throws {
        var state = LocalState()
        let item = SavedSearch(name: "API", scope: .all, query: "type:pdf", filter: .init())
        try state.saveSearch(item)
        for bad in [
            SavedSearch(name: "api", scope: .all, query: "新条件", filter: .init()),
            SavedSearch(name: " ", scope: .all, query: "x", filter: .init()),
            SavedSearch(name: "empty", scope: .all, query: "", filter: .init()),
            SavedSearch(name: "invalid", scope: .all, query: "tag:", filter: .init()),
            SavedSearch(name: "tag", scope: .all, query: "", filter: .init(tag: "第一,第二")),
            SavedSearch(name: "global", scope: .all, query: "x", filter: .init(recursive: false))
        ] {
            #expect(throws: Problem.self) { try state.saveSearch(bad) }
            #expect(state.searches == [item])
        }
        for n in 1..<DiscoveryPolicy.searches {
            try state.saveSearch(.init(name: String(n), scope: .saved, query: "", filter: .init(kind: .note)))
        }
        #expect(throws: Problem.self) { try state.saveSearch(.init(name: "limit", scope: .all, query: "x", filter: .init())) }
        #expect(state.searches?.count == DiscoveryPolicy.searches)
    }

    @Test func sheetProducesEscapedLiteralTokensAndSeparateFilters() throws {
        var criteria = SearchCriteria(keywords: "部门", phrase: #"包含 "引号""#, excluded: "测试 记录", folder: "客户 交付",
                                      author: "张三", start: "2026-01-01", end: "2027-01-01", tag: "验收",
                                      kind: .word, recursive: false)
        let result = try criteria.build(scope: .library(key.library))
        let query = try AdvancedQuery(result.query)
        #expect(query.terms == ["部门", #"包含 "引号""#])
        #expect(query.exclusions == ["测试 记录"])
        #expect(query.paths.first?.parts == [Organization.key("客户 交付")])
        #expect(query.requirements.count == 3)
        #expect(result.filter == LibraryFilter(kind: .word, tag: "验收", recursive: false))
        #expect(try criteria.build(scope: .all).filter.recursive)
        criteria.end = "2026-01-01"
        #expect(throws: Problem.self) { _ = try criteria.build(scope: .all) }
        #expect(throws: Problem.self) { _ = try SearchCriteria().build(scope: .all) }
        #expect(throws: Problem.self) { _ = try SearchCriteria(kind: .root).build(scope: .folder(key.library, UUID())) }
    }

    @Test func formCountsOnlyEmittedTokensAndRejectsControlCharacters() throws {
        let literal = String(repeating: "甲", count: Policy.maxQuery - AdvancedQuery.quoted("").count)
        let result = try SearchCriteria(phrase: literal).build(scope: .all)
        #expect(result.query == AdvancedQuery.quoted(literal))
        #expect(throws: Problem.self) { _ = try SearchCriteria(phrase: literal + "乙").build(scope: .all) }
        #expect(throws: Problem.self) { _ = try SearchCriteria(phrase: "验收\n").build(scope: .all) }
        #expect(throws: Problem.self) { _ = try SearchCriteria(folder: "\t交接").build(scope: .all) }
        #expect(throws: Problem.self) { _ = try SearchCriteria(start: "2026-02-29").build(scope: .all) }
    }

    @Test func relevanceAndCandidatesIntersectScopeAndFavorites() throws {
        let parent = LibraryFolder(name: "交付")
        let child = LibraryFolder(name: "研发", parentID: parent.id)
        let title = Document(title: "告警", body: "", modified: .distantPast, folderID: parent.id, tags: ["验收"])
        let body = Document(title: "报告", body: "告警通知", modified: .now, folderID: child.id, tags: ["验收"])
        let other = Document(title: "告警", body: "测试", modified: .now, tags: ["验收"])
        let library = Library(id: key.library, name: "团队", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [body, title, other], folders: [parent, child])
        let shelf = Shelf(library: library, mode: .readOnly)
        let query = try AdvancedQuery("告警 -测试 tag:验收")
        let scope = Scope.folder(library.id, parent.id)
        let b = EntryKey(library: library.id, document: body.id)
        let t = EntryKey(library: library.id, document: title.id)
        let state = LocalState(favorites: [b])
        let result = Catalogue.evaluate(shelves: [shelf], state: state, scope: scope, query: query)
        #expect(result.entries.map(\.id) == [t,b])
        #expect(result.matches[t]?.term == "")
        #expect(result.matches[b]?.term == "告警")
        #expect(Catalogue.evaluate(shelves: [shelf], state: state, scope: scope, query: query,
                                   relevance: false).entries.map(\.id) == [b,t])
        #expect(Catalogue.evaluate(shelves: [shelf], state: state, scope: .saved, query: query,
                                   candidates: [t]).entries.isEmpty)
        #expect(Catalogue.evaluate(shelves: [shelf], state: state, scope: scope, query: query,
                                   filter: .init(recursive: false)).entries.map(\.id) == [t])
        #expect(Catalogue.evaluate(shelves: [shelf], state: state, scope: .folder(library.id, UUID()),
                                   query: query).entries.isEmpty)
        #expect(Catalogue.entries(shelves: [shelf], state: state, scope: .all, query: "type:invalid").isEmpty)
    }
}
