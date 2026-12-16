import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("多篇笔记跨启动恢复")
struct EditorWorkspaceTests {
    private enum Sample {
        static let library = "临时书店", title = "读书笔记"
        static let body = "e\u{301} 春天的书架", normalized = "é 春天的书架"
        static let draft = "手工编排的共读清单", attachment = "待核对的资料.txt"
        static let folder = "活动材料", tag = "听众", property = "人数", value = "十二"
        static let scroll: CGFloat = 178
        static let selection = NSRange(location: 3, length: 2)
        static let surplus = 3
    }

    @MainActor
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let id = UUID()
        let folder = LibraryFolder(name: Sample.folder)
        let a = Document(title: Sample.title, body: Sample.body)
        let b = Document(title: Sample.title, body: Sample.body)
        let new = Document(title: "", body: "")
        var library: Library { make([a, b]) }
        var shelves: [Shelf] { [Shelf(library: library, mode: .local)] }
        func make(_ docs: [Document], root: URL? = nil) -> Library {
            Library(id: id, name: Sample.library, revision: UUID(), root: root ?? self.root,
                    documents: docs, folders: [folder])
        }
        func record(_ doc: Document, existing: Bool, id: UUID = UUID(), body: String = Sample.draft) throws -> DraftRecord {
            try DraftRecord(id: id, library: library, original: doc, existing: existing, folderID: folder.id,
                            title: Sample.title, body: body, tags: Sample.tag,
                            attributes: [.init(name: Sample.property, value: Sample.value)],
                            fileNames: [Sample.attachment], removedNames: [])
        }
        func tab(_ doc: Document, draft: DraftRecord? = nil) -> EditorSession {
            EditorSession(library: library, document: doc, files: [], recovered: draft)
        }
        func snapshot(_ tabs: [EditorSession], active: EditorSession? = nil) throws -> EditorWorkspace {
            var state = EditorTabState()
            for tab in tabs { state.open(tab) }
            state.select(active?.id)
            let encoded = try JSONEncoder().encode(#require(EditorWorkspace.capture(state, shelves: shelves)))
            return try JSONDecoder().decode(EditorWorkspace.self, from: encoded)
        }
    }

    @Test("同名原文、新稿和旧稿按原顺序恢复，草稿独立，附件仍需核对")
    func mixed() throws {
        let f = Fixture()
        let edited = try f.record(f.b, existing: true)
        let fresh = try f.record(f.new, existing: false)
        let tabs = [f.tab(f.b, draft: edited), f.tab(f.new, draft: fresh), f.tab(f.a)]
        let saved = try f.snapshot(tabs, active: tabs[1])
        let recovered = saved.restore(shelves: f.shelves, drafts: [fresh, edited])
        #expect(recovered.tabs.map(\.key) == tabs.map(\.key))
        #expect(recovered.tabs.map(\.needsDecision) == [true, true, false])
        #expect(recovered.tabs.map(\.existing) == [true, false, true])
        let current = try #require(recovered.active)
        #expect(current.id == fresh.id && current.original.id == f.new.id)
        #expect(current.input.body == Sample.draft)
        #expect(current.input.folderID == f.folder.id && current.input.tags == Sample.tag)
        #expect(current.input.attributes == fresh.attributes)
        #expect(current.input.needsAttachmentReview && current.input.files.isEmpty && !current.ready)
        #expect(current.markdown == nil)
    }

    @Test("知识库保持激活，关闭的笔记和空白新标签都不恢复")
    func libraryAndBlank() throws {
        let f = Fixture()
        let a = f.tab(f.a), b = f.tab(f.b), blank = f.tab(f.new)
        var state = EditorTabState()
        state.open(blank)
        #expect(EditorWorkspace.capture(state, shelves: f.shelves) == nil)
        state.open(a)
        state.open(b)
        state.remove(b)
        state.select(nil)
        let saved = try #require(EditorWorkspace.capture(state, shelves: f.shelves))
        let result = saved.restore(shelves: f.shelves, drafts: [])
        #expect(result.selection == nil)
        #expect(result.tabs.map(\.key) == [a.key])
    }

    @Test("库未挂载、只读、示例或路径变化时不恢复编辑器")
    func unavailableLibrary() throws {
        let f = Fixture(), tab = f.tab(f.a)
        let saved = try f.snapshot([tab], active: tab)
        let moved = f.make([f.a], root: f.root.appending(path: Sample.folder))
        #expect(saved.restore(shelves: [], drafts: []).tabs.isEmpty)
        #expect(saved.restore(shelves: f.shelves, drafts: nil).tabs.isEmpty)
        for shelf in [Shelf(library: f.library, mode: .readOnly), Shelf(library: f.library, mode: .example),
                      Shelf(library: moved, mode: .editor), Shelf(library: f.make([f.b]), mode: .local)] {
            #expect(saved.restore(shelves: [shelf], drafts: []).tabs.isEmpty)
        }
    }

    @Test("有草稿的标签只匹配记录的身份，原文冲突、草稿丢失或被换掉时不回退到正式文档")
    func conflicts() throws {
        let f = Fixture(), record = try f.record(f.b, existing: true)
        let clean = f.tab(f.a), dirty = f.tab(f.b, draft: record)
        let saved = try f.snapshot([clean, dirty], active: dirty)
        var changed = f.b
        changed.body = Sample.draft
        let other = try f.record(f.b, existing: true)
        let wrong = try f.record(f.new, existing: false, id: record.id)
        for state in [saved.restore(shelves: f.shelves, drafts: []),
                      saved.restore(shelves: f.shelves, drafts: [other]),
                      saved.restore(shelves: f.shelves, drafts: [wrong]),
                      saved.restore(shelves: [Shelf(library: f.make([f.a, changed]), mode: .editor)], drafts: [record])] {
            #expect(state.tabs.map(\.key) == [clean.key])
            #expect(state.selection == nil)
        }
        let appeared = try f.record(f.a, existing: true)
        #expect(saved.restore(shelves: f.shelves, drafts: [appeared]).tabs.isEmpty)
    }

    @Test("仅正文逐字节一致才套用旧位置，未访问的后台标签能再次保存位置")
    func positions() throws {
        let f = Fixture(), tab = f.tab(f.a)
        let position = try #require(EditorPosition(mode: .split, focused: false, showingOutline: true,
                                                  wide: true, selection: Sample.selection, scrollY: Sample.scroll))
        tab.resumePosition = position
        let saved = try f.snapshot([tab])
        let first = saved.restore(shelves: f.shelves, drafts: [])
        let again = try #require(EditorWorkspace.capture(first, shelves: f.shelves))
        #expect(again.items.first?.position == position)
        var changed = f.a
        changed.body = Sample.normalized
        let updated = saved.restore(shelves: [Shelf(library: f.make([changed]), mode: .editor)], drafts: [])
        #expect(updated.tabs.count == 1)
        #expect(updated.tabs.first?.resumePosition == nil)
        #expect(updated.tabs.first?.input.body.utf8.elementsEqual(Sample.normalized.utf8) == true)
    }

    @Test("标签定位记录不复制标题、正文、标签、属性、目录或资料路径")
    func privacy() throws {
        let f = Fixture(), record = try f.record(f.new, existing: false)
        let saved = try f.snapshot([f.tab(f.a), f.tab(f.new, draft: record)])
        let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        for secret in [Sample.title, Sample.library, Sample.body, Sample.draft, Sample.attachment, Sample.folder,
                       Sample.tag, Sample.property, Sample.value, f.root.lastPathComponent] {
            #expect(!encoded.contains(secret))
        }
    }

    @Test("旧设置默认开启，关闭选项后不保留历史标签引用")
    func optOut() throws {
        let legacy = try JSONDecoder().decode(LocalState.self, from: JSONEncoder().encode(LocalState()))
        #expect(legacy.restoresEditors)
        let settings = LocalState(writingTabs: .disabled)
        let copy = try JSONDecoder().decode(LocalState.self, from: JSONEncoder().encode(settings))
        #expect(!copy.restoresEditors && copy.writingTabs?.items.isEmpty == true)
    }

    @Test("损坏、重复和超限的标签记录不会导致挂载和收藏丢失")
    func malformed() throws {
        let f = Fixture(), tab = f.tab(f.a)
        let saved = try f.snapshot([tab], active: tab)
        let settings = LocalState(favorites: [tab.key], examples: false, writingTabs: saved)
        let root = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        let envelope = try #require(root["writingTabs"] as? [String: Any])
        let row = try #require((envelope["items"] as? [[String: Any]])?.first)
        var garbage = row
        garbage["location"] = "AA=="
        func change(_ key: String, _ value: Any) -> [String: Any] {
            var next = envelope
            next[key] = value
            return next
        }
        for malformed in [change("items", [row, row]), change("schema", Int.max), change("items", [garbage]),
                          change("items", Array(repeating: row, count: EditorRestorePolicy.maxTabs + 1)),
                          change("selected", ["library": UUID().uuidString, "document": UUID().uuidString])] {
            var json = root
            json["writingTabs"] = malformed
            let decoded = try JSONDecoder().decode(LocalState.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(decoded.favorites.contains(tab.key) && !decoded.examples)
            #expect(decoded.writingTabs?.damaged == true && decoded.writingTabs?.items.isEmpty == true)
        }
    }

    @Test("无效的位置选项只重置该页位置")
    func badPosition() throws {
        let f = Fixture(), tab = f.tab(f.a)
        let saved = try f.snapshot([tab], active: tab)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        var items = try #require(object["items"] as? [[String: Any]])
        items[0]["position"] = ["mode": "unknown", "location": Int.max]
        object["items"] = items
        let archive = try JSONDecoder().decode(EditorWorkspace.self, from: JSONSerialization.data(withJSONObject: object))
        let state = archive.restore(shelves: f.shelves, drafts: [])
        #expect(state.active?.key == tab.key && state.active?.resumePosition == nil)
    }

    @Test("超过上限时优先保留活动标签和未保存的草稿，保留顺序")
    func overflow() throws {
        let f = Fixture()
        let docs = (0..<(EditorRestorePolicy.maxTabs + Sample.surplus)).map { _ in
            Document(title: Sample.title, body: Sample.body)
        }
        let library = f.make(docs), shelves = [Shelf(library: library, mode: .editor)]
        var state = EditorTabState()
        for doc in docs { state.open(EditorSession(library: library, document: doc, files: [])) }
        let active = try #require(state.active)
        let record = try f.record(f.new, existing: false)
        state.open(f.tab(f.new, draft: record))
        state.select(active.id)
        let saved = try #require(EditorWorkspace.capture(state, shelves: shelves))
        #expect(saved.truncated && saved.items.count == EditorRestorePolicy.maxTabs)
        let restored = saved.restore(shelves: shelves, drafts: [record])
        #expect(restored.active?.key == active.key)
        #expect(restored.tabs.last?.id == record.id)
        #expect(restored.tabs.first?.key == state.tabs.first?.key)
    }
}
