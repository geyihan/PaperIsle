import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct BoardTests {
    private let field = DocumentField.status.rawValue
    private func shelf(_ docs: [Document], folders: [LibraryFolder] = [], mode: AccessMode = .local,
                       id: UUID = UUID(), revision: UUID = UUID()) -> Shelf {
        let library = Library(id: id, name: "项目", revision: revision, root: FileManager.default.temporaryDirectory,
                              documents: docs, folders: folders)
        return Shelf(library: library, mode: mode)
    }

    @Test func changePreservesAllOtherPropertiesEvenForAliases() throws {
        let original = Document(title: "同名", body: "[[历史]]\r\n- [ ] 检查", folderID: UUID(),
                                tags: ["Api"], attributes: ["STATUS": "open", "作者": "组内"],
                                references: ["历史": UUID()], position: 4)
        let first = try BoardStatus.updating(original, to: "待复核")
        #expect(BoardStatus.value(in: first) == "待复核")
        let moved = try BoardStatus.updating(first, to: "验收")
        #expect(moved.attributes == ["STATUS": "open", "作者": "组内", field: "验收"])
        #expect(try BoardStatus.updating(moved, to: "验收") == moved)
        #expect(try BoardStatus.updating(moved, to: nil) == original)
        #expect(try BoardStatus.updating(original, to: nil) == original)
    }

    @Test func nonCanonicalOrAmbiguousFieldsNeverCauseSilentRepair() throws {
        let base = Document(title: "甲", body: "正文")
        let invalid = ["", "   ", " 待办", "已确认 ", "中\t断", "\n", "未\u{2028}完", "a\u{0}b",
                       String(repeating: "A", count: Policy.maxAttributeValue + 1),
                       "e" + String(repeating: "\u{301}", count: Policy.maxAttributeValue * 3)]
        for status in invalid {
            #expect(throws: Problem.self) { try BoardStatus.updating(base, to: status) }
        }
        var damaged = base
        damaged.attributes = [field: "已确认", " 状态": "收集"]
        #expect(throws: Problem.self) { try BoardStatus.updating(damaged, to: nil) }
        damaged.attributes = ["API": "v1", "api": "v2"]
        #expect(throws: Problem.self) { try BoardStatus.updating(damaged, to: "发布") }
    }

    @Test func capacityAllowsChangesButRejectsAdditionalProperties() throws {
        var base = Document(title: "边界", body: "容量")
        base.attributes = Dictionary(uniqueKeysWithValues: (0..<Policy.maxAttributes).map { ("属性\($0)", "值") })
        #expect(throws: Problem.self) { try BoardStatus.updating(base, to: "已完成") }
        base.attributes.removeValue(forKey: "属性0")
        let maximum = String(repeating: "文", count: Policy.maxAttributeValue)
        let filled = try BoardStatus.updating(base, to: maximum)
        #expect(filled.attributes.count == Policy.maxAttributes)
        #expect(try BoardStatus.updating(filled, to: "完成").attributes[field] == "完成")
        #expect(try BoardStatus.updating(filled, to: nil) == base)
    }

    @Test func distinctColumnsForMissingAndLiteralValues() throws {
        let docs = [Document(title: "同名", body: "根")] + ["未设置", "Open", "open", "已完成"].map {
            Document(title: "同名", body: "正文", attributes: [field: $0])
        }
        let report = try BoardReport(shelf: shelf(docs), folderID: nil, query: "")
        let occupied = report.columns.filter { !$0.entries.isEmpty }
        #expect(occupied.count == docs.count)
        #expect(report.count == report.total)
        #expect(occupied.first?.id == .unassigned)
        #expect(occupied.first?.entries.first?.doc == docs.first)
        #expect(occupied.allSatisfy { $0.entries.count == 1 })
        #expect(Set(occupied.map(\.id.title)).count == docs.count)
        #expect(Set(report.choices).isSuperset(of: BoardStatus.presets))
        let reversed = try BoardReport(shelf: shelf(docs.reversed()), folderID: nil, query: "")
        #expect(report.columns.map(\.id) == reversed.columns.map(\.id))
    }

    @Test func movesKeepCurrentTargetsInPlaceAndRefreshCounts() throws {
        let doc = Document(title: "待整理", body: "本周")
        let source = shelf([doc])
        let report = try BoardReport(shelf: source, folderID: nil, query: "")
        let target = try BoardStatus.updating(doc, to: "已完成")
        let changed = shelf([target], id: source.id)
        let updated = try BoardReport(shelf: changed, folderID: nil, query: "", previous: report)
        #expect(report.columns.map(\.id) == updated.columns.map(\.id))
        #expect(updated.columns.first?.entries.isEmpty == true)
        #expect(updated.columns.last?.entries.first?.doc == target)
    }

    @Test func nestedScopeRetainsDestinationsWhileSearching() throws {
        var folders = [LibraryFolder(name: "层级")]
        for level in 1...900 { folders.append(LibraryFolder(name: "层\(level)", parentID: folders.last?.id)) }
        let id = try #require(folders.first?.id)
        let deep = Document(title: "交付", body: "正文关键词", folderID: folders.last?.id, tags: ["检查"])
        let inner = Document(title: "交付", body: "同名", folderID: id, attributes: [field: "自定义"])
        let outside = Document(title: "交付", body: "正文关键词", tags: ["检查"], attributes: [field: "库根专用"])
        let scoped = shelf([outside, deep, inner], folders: folders)
        let report = try BoardReport(shelf: scoped, folderID: id, query: "tag:检查 正文关键词")
        #expect(report.total == 2)
        #expect(report.count == 1)
        #expect(report.columns.flatMap(\.entries).map(\.doc) == [deep])
        #expect(report.choices.contains(BoardStatus(value: "自定义")))
        #expect(!report.choices.contains(BoardStatus(value: "库根专用")))
        #expect(try BoardReport(shelf: scoped, folderID: id, query: "空结果").count == 0)
        #expect(try BoardReport(shelf: scoped, folderID: nil, query: "").count == 3)
    }

    @Test func missingScopesAndInvalidQueriesNeverBroadenResults() throws {
        let base = shelf([])
        #expect(try BoardReport(shelf: base, folderID: nil, query: "").total == 0)
        #expect(throws: Problem.self) { try BoardReport(shelf: base, folderID: UUID(), query: "") }
        for query in ["type:未知", "tag:", "\n", String(repeating: "x", count: Policy.maxQuery + 1)] {
            #expect(throws: Problem.self) { try BoardReport(shelf: base, folderID: nil, query: query) }
        }
        let doc = Document(title: "重复", body: "正文")
        #expect(throws: Problem.self) { try BoardReport(shelf: shelf([doc, doc]), folderID: nil, query: "") }
    }

    @Test func transfersRequireTheSameVisibleSnapshotAndSingleWritableCard() throws {
        let doc = Document(title: "名称", body: "符合条件")
        let hidden = Document(title: "另一篇", body: "其他")
        let base = shelf([doc, hidden], mode: .editor)
        let result = try BoardReport(shelf: base, folderID: nil, query: "符合")
        let entry = try #require(result.columns.first?.entries.first)
        let token = result.transfer(for: entry)
        let copy = try JSONDecoder().decode(BoardCardTransfer.self, from: JSONEncoder().encode(token))
        #expect(try result.source([copy], in: base).doc == doc)
        let forged = BoardCardTransfer(snapshot: result.id, key: EntryKey(library: base.id, document: hidden.id))
        let otherLibrary = BoardCardTransfer(snapshot: result.id, key: EntryKey(library: UUID(), document: doc.id))
        for tokens in [[], [token, copy], [forged], [otherLibrary]] {
            #expect(throws: Problem.self) { try result.source(tokens, in: base) }
        }
        let later = try BoardReport(shelf: base, folderID: nil, query: "")
        #expect(throws: Problem.self) { try later.source([copy], in: base) }
        let stale = shelf([doc, hidden], mode: .editor, id: base.id)
        #expect(throws: Problem.self) { try result.source([copy], in: stale) }
        var changed = doc
        changed.body = "过期"
        let inconsistent = shelf([changed, hidden], mode: .editor, id: base.id, revision: base.library.revision)
        #expect(throws: Problem.self) { try result.source([copy], in: inconsistent) }
        for mode in [AccessMode.readOnly, .example] {
            var locked = base
            locked.mode = mode
            #expect(throws: Problem.self) { try result.source([copy], in: locked) }
            let report = try BoardReport(shelf: locked, folderID: nil, query: "")
            #expect(report.count == 2)
            #expect(report.columns.count == 1)
            #expect(throws: Problem.self) { try report.source([report.transfer(for: entry)], in: locked) }
        }
    }

    @Test func saveRoundTripKeepsModificationDateAndRecordsHistory() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let initial = try LibraryStore.create(at: home.appending(path: "资料"), name: "资料")
        let doc = Document(title: "甲", body: "[[后来新增]]\n- [x] 确认", tags: ["交接"])
        let library = try LibraryStore.save(Document(title: "后来新增", body: "不应重新绑定"),
                                            in: LibraryStore.save(doc, in: initial))
        let base = Shelf(library: library, mode: .local)
        let report = try BoardReport(shelf: base, folderID: nil, query: "tag:交接")
        let entry = try #require(report.columns.first?.entries.first)
        let update = try BoardStatus.updating(entry.doc, to: "通过审核")
        let drafts = try DraftStore.load(home: home)
        _ = try InlineEdit.save(update, replacing: entry, in: base, drafts: drafts, home: home)
        let reopened = try LibraryStore.load(at: library.root)
        #expect(reopened.documents.first { $0.id == doc.id } == update)
        #expect(try DocumentHistory.list(entry.id, at: home).records.count == 1)
        #expect(throws: Problem.self) {
            try InlineEdit.save(update, replacing: entry, in: base, drafts: drafts, home: home)
        }
    }
}
