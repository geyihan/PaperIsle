import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机检索范围与来源")
struct SemanticCorpusTests {
    private let prompt = "回顾"
    private func shelf(_ docs: [Document], folders: [LibraryFolder] = [], id: UUID = UUID()) -> Shelf {
        let library = Library(id: id, name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: id.uuidString),
                              documents: docs, folders: folders)
        return Shelf(library: library, mode: .readOnly)
    }

    private func corpus(_ selection: SemanticSelection, key: EntryKey? = nil) throws -> SemanticCorpus {
        let intent = try key.map { SemanticIntent(similarTo: $0) } ?? SemanticIntent(query: prompt)
        return try SemanticCorpus(selection: selection, intent: intent)
    }

    @Test func scopeBeforeContentAndSameDocumentID() throws {
        let root = LibraryFolder(name: "目录")
        let child = LibraryFolder(name: "子目录", parentID: root.id)
        let top = Document(title: "标题", body: "原文", folderID: root.id, tags: ["专题"])
        let sub = Document(title: "子文", body: "原文", folderID: child.id, tags: ["专题"])
        let unrelated = Document(title: "另一篇", body: "原文", folderID: root.id)
        let library = shelf([top, sub, unrelated], folders: [root, child])
        let other = shelf([Document(id: top.id, title: "标题", body: "外部文档")])
        let target = EntryKey(library: library.id, document: top.id)
        let peer = EntryKey(library: other.id, document: top.id)
        let scope = Scope.folder(library.id, root.id)
        let selection = SemanticSelection(shelves: [library, other], state: .init(), scope: scope,
                                          query: "原文 -子文", filter: .init(tag: "专题"))
        let result = try corpus(selection)
        #expect(result.candidates.map(\.id) == [target])
        #expect(result.candidates.first?.revision == library.library.revision)
        #expect(result.candidates.first?.passages.map(\.text) == ["标题", "原文"])
        #expect(throws: Problem.self) { try corpus(selection, key: peer) }
        #expect(try corpus(selection, key: target).candidates.isEmpty)
        let direct = SemanticSelection(shelves: [library], state: .init(), scope: scope, surface: .home)
        #expect(try corpus(direct).candidates.count == 2)
        let nested = SemanticSelection(shelves: [library], state: .init(), scope: scope)
        #expect(try corpus(nested).candidates.count == 3)
        let saved = SemanticSelection(shelves: [library, other], state: .init(favorites: [peer]), scope: .saved)
        #expect(try corpus(saved).candidates.map(\.id) == [peer])
    }

    @Test func smartRecentAndUnavailableScopes() throws {
        let doc = Document(title: "标题", body: "正文")
        let first = shelf([doc]), second = shelf([doc])
        let id = EntryKey(library: first.id, document: doc.id)
        let rule = SmartRule(name: "规则", libraryID: first.id, query: "标题")
        var state = LocalState(rules: [rule])
        state.recordVisit(id)
        let both = [first, second]
        let smart = SemanticSelection(shelves: both, state: state, scope: .smart(rule.id))
        #expect(try corpus(smart).candidates.map(\.id) == [id])
        let recent = SemanticSelection(shelves: both, state: state, scope: .all, surface: .recent)
        #expect(try corpus(recent).candidates.map(\.id) == [id])
        let restricted = SemanticSelection(shelves: both, state: state, scope: .all,
                                           surface: .recent, recentLibrary: second.id)
        #expect(try corpus(restricted).candidates.isEmpty)
        for scope: Scope in [.library(first.id), .folder(second.id, UUID()), .smart(rule.id), .smart(UUID())] {
            let missing = SemanticSelection(shelves: [second], state: state, scope: scope)
            #expect(throws: Problem.self) { try corpus(missing) }
        }
        for bad in [SemanticSelection(shelves: [first, first], state: state, scope: .all),
                    SemanticSelection(shelves: [shelf([doc, doc])], state: state, scope: .all),
                    SemanticSelection(shelves: both, state: state, scope: .all, query: "\"未闭合"),
                    SemanticSelection(shelves: both, state: state, scope: .all, filter: .init(tag: " "))] {
            #expect(throws: Problem.self) { try corpus(bad) }
        }
    }

    @Test func originalOffsetsAndUnsafeLongGrapheme() throws {
        let first = "𠮷" + String(repeating: "文", count: SemanticPolicy.maxPassageCharacters - 1)
        let second = "e\u{301}\n尾"
        let doc = Document(title: "标题", body: first + second)
        let library = shelf([doc])
        let result = try corpus(.init(shelves: [library], state: .init(), scope: .all))
        let source = try #require(result.candidates.first)
        #expect(!source.truncated)
        #expect(source.passages.last == .init(origin: .body(utf16Offset: first.utf16.count), text: second))
        let oversized = "a" + String(repeating: "\u{301}", count: SemanticPolicy.maxPassageBytes)
        let huge = shelf([Document(title: "标题", body: oversized)])
        let cut = try corpus(.init(shelves: [huge], state: .init(), scope: .all))
        #expect(cut.truncated)
        #expect(cut.candidates.first?.passages.map(\.text) == ["标题"])
    }

    @Test func budgetAppliesAfterSeedAndFiltering() throws {
        let count = SemanticPolicy.maxCandidates + 2
        let docs = (0..<count).map { Document(title: "测试\($0)", body: "内容", modified: Date(timeIntervalSince1970: Double($0))) }
        let library = shelf(docs)
        let selection = SemanticSelection(shelves: [library], state: .init(), scope: .all)
        let last = EntryKey(library: library.id, document: docs[0].id)
        let result = try corpus(selection, key: last)
        #expect(result.omitted == 1)
        #expect(result.candidates.count == SemanticPolicy.maxCandidates)
        #expect(!result.candidates.contains { $0.id == last })
        guard case .document(let seed) = result.seed else { Issue.record("缺少种子"); return }
        #expect(seed.id == last)
    }

    @Test func cancelledWorkNeverDeliversPartialScope() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try corpus(.init(shelves: [], state: .init(), scope: .all))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
