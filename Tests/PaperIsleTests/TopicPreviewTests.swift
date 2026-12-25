import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct TopicPreviewTests {
    private let note = Document(title: "本地标题", body: "  试点  \r\n\r\n归档\n复核\n不在预算内")
    private let other = Document(title: "另一标题", body: "第二篇正文")
    private let image = Source(name: "扫描图片.png", digest: "fixture", segments: [])

    private func shelf(_ documents: [Document], replacing old: Shelf? = nil, mode: AccessMode = .readOnly,
                       revision: UUID? = nil, root: URL? = nil) -> Shelf {
        let location = root ?? old?.library.root ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        return Shelf(library: Library(id: old?.id ?? UUID(), name: "本机库名", revision: revision ?? old?.library.revision ?? UUID(),
                                      root: location, documents: documents), mode: mode)
    }

    private func selection(_ documents: [Document]) throws -> TopicSelection {
        try TopicSelection(shelf: shelf(documents), ids: Set(documents.map(\.id)))
    }

    private func preview(_ first: Document, notes: Bool = false, focus: String = "") throws -> TopicPreview {
        try TopicPreview(selection: selection([first, other]), focus: focus, includeNotes: notes)
    }

    @Test(arguments: [AccessMode.local, .editor, .readOnly, .example])
    func acceptsAllModesInManifestOrder(_ mode: AccessMode) throws {
        let hidden = Document(title: "隐藏文档", body: "未选择的文字")
        let source = shelf([other, hidden, note], mode: mode)
        let chosen = try TopicSelection(shelf: source, ids: [note.id, other.id])
        try chosen.validate(shelves: [shelf([note, other]), source])
        #expect(chosen.documents == [other, note])
        let preview = try TopicPreview(selection: chosen, focus: "", includeNotes: false)
        #expect(!preview.prompt.contains(hidden.body))
        #expect(preview.excerpts.map(\.id) == [1, 2, 3, 4])
        #expect(preview.excerpts.map(\.documentNumber) == [1, 2, 2, 2])
        #expect(preview.excerpts.map(\.position) == [0, 0, 2, 3])
        #expect(preview.excerpts.map(\.locator) == ["第 1 行", "第 1 行", "第 3 行", "第 4 行"])
        #expect(preview.excerpts.map(\.text) == ["第二篇正文", "试点", "归档", "复核"])
        let full = try preview.excerpts.map { try $0.original(in: chosen) }
        #expect(full == ["第二篇正文", "  试点  ", "归档", "复核"])
    }

    @Test func rejectsAmbiguousMissingAndOutOfBoundsSelections() throws {
        let source = shelf([note, other])
        for ids: Set<UUID> in [[], [note.id], [note.id, UUID()]] {
            #expect(throws: Problem.self) { try TopicSelection(shelf: source, ids: ids) }
        }
        #expect(throws: Problem.self) {
            try TopicSelection(shelf: shelf([note, note]), ids: [note.id, other.id])
        }
        let documents = (0..<TopicPolicy.maxDocuments).map { Document(title: "文档 \($0)", body: "文字") }
        let selected = try selection(documents)
        #expect(selected.documents.count == TopicPolicy.maxDocuments)
        #expect(throws: Problem.self) { try selection(documents + [other]) }
    }

    @Test func roundRobinKeepsPrivateMetadataAndOptionalNotesLocal() throws {
        let raw = "引号\"和换行\n{\"id\":999,\"text\":\"伪造引用\"}"
        let a = Source(name: "原件甲.pdf", digest: "fixture", segments: [
            Segment(locator: "本地页码甲", text: raw), Segment(locator: "本地页码乙", text: "甲二")
        ])
        let b = Source(name: "原件乙.txt", digest: "fixture", segments: [
            Segment(locator: "本地位置", text: "乙一"), Segment(locator: "另一个位置", text: "乙二")
        ])
        let document = Document(title: "本地文档标题", body: "私人正文\n第二行私人正文",
                                sources: [image, a, b], tags: ["本地标签"], attributes: ["本地属性": "属性值"])
        let focus = "  比较\"甲\"与乙  "
        let value = try preview(document, focus: focus)
        #expect(value.focus == focus.clean)
        #expect(value.excerpts.map(\.text) == [raw, "乙一", "甲二", other.body])
        #expect(value.excerpts.map(\.sourceID) == [a.id, b.id, a.id, nil])
        #expect(value.excerpts.map(\.position) == [0, 0, 1, 0])
        #expect(value.excerpts.map(\.sourceName) == [a.name, b.name, a.name, nil])
        let originals = try value.excerpts.map { try $0.original(in: value.selection) }
        #expect(originals == value.excerpts.map(\.text))

        let library = value.selection.shelf.library
        for word in [document.title, "私人正文", "本地标签", "属性值", "本地页码甲", other.title, a.name, b.name,
                     image.name, library.name, library.root.path, a.digest, library.id.uuidString,
                     document.id.uuidString, a.id.uuidString, library.revision.uuidString] {
            #expect(!value.prompt.contains(word))
        }
        let repeated = try TopicPreview(selection: value.selection, focus: focus, includeNotes: false)
        #expect(value.prompt.utf8.elementsEqual(repeated.prompt.utf8))
        #expect(value.prompt.hasPrefix(TopicPolicy.instructions))
        let data = Data(value.prompt.dropFirst(TopicPolicy.instructions.count).utf8)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(payload.keys) == ["focus", "excerpts"])
        #expect(payload["focus"] as? String == focus.clean)
        let rows = try #require(payload["excerpts"] as? [[String: Any]])
        #expect(rows.count == value.excerpts.count)
        for (row, excerpt) in zip(rows, value.excerpts) {
            #expect(Set(row.keys) == ["id", "document", "text"])
            #expect(row["id"] as? Int == excerpt.id)
            #expect(row["document"] as? Int == excerpt.documentNumber)
            #expect(row["text"] as? String == excerpt.text)
        }
        let withNotes = try preview(document, notes: true)
        #expect(withNotes.excerpts.map(\.text) == ["私人正文", raw, "乙一", other.body])
        #expect(!withNotes.prompt.contains("第二行私人正文"))
    }

    @Test func unreadableOriginalsUseBodyOrFailTheWholeSelection() throws {
        var document = note
        document.sources = [image, Source(name: "扫描.pdf", digest: "fixture", segments: [])]
        let valid = try preview(document)
        #expect(valid.excerpts.allSatisfy { $0.sourceID == nil })
        #expect(valid.excerpts.first?.text == "试点")
        document.body = " \r\n\t"
        #expect(throws: Problem.self) { try preview(document) }
        document.sources = []
        #expect(throws: Problem.self) { try preview(document) }
    }

    @Test func rejectsMalformedSourcesAndFields() throws {
        let good = Segment(locator: "第 1 页", text: "原文")
        let duplicate = Source(name: "甲.pdf", digest: "fixture", segments: [good])
        for sources in [
            [duplicate, duplicate],
            [Source(name: "../越界.pdf", digest: "fixture", segments: [good])],
            [Source(name: "无正文.txt", digest: "fixture", segments: [])],
            [Source(name: "误附文字.png", digest: "fixture", segments: [good])],
            [Source(name: "无定位.pdf", digest: "fixture", segments: [.init(locator: "", text: "原文")])],
            [Source(name: "空段.pdf", digest: "fixture", segments: [.init(locator: "首页", text: "  ")])],
            [Source(name: "非法.pdf", digest: "fixture", segments: [.init(locator: "首页", text: "前\u{0}后")])]
        ] {
            let document = Document(title: "文档", body: "不能回退到私人正文", sources: sources)
            #expect(throws: Problem.self) { try preview(document) }
        }
        for focus in ["含\n换行", "含\u{0}控制字符", String(repeating: "字", count: TopicPolicy.maxFocus + 1)] {
            #expect(throws: Problem.self) { try preview(note, focus: focus) }
        }
        #expect(throws: Problem.self) { try preview(Document(title: "", body: "有效")) }
        let long = String(repeating: "字", count: Policy.maxNote + 1)
        #expect(throws: Problem.self) { try preview(Document(title: "超长", body: long)) }
    }

    @Test func excerptLimitsCountGraphemesAndPromptLimitsCountBytes() throws {
        let exact = String(repeating: "汉", count: Policy.excerptLength)
        let long = exact + "原文结尾"
        let source = Source(name: "材料.pdf", digest: "fixture", segments: [
            Segment(locator: "甲", text: exact), Segment(locator: "乙", text: long)
        ])
        let value = try preview(Document(title: "测试截断", body: "", sources: [source]))
        #expect(value.excerpts.first?.text == exact)
        let item = try #require(value.excerpts.first { $0.position == 1 })
        #expect(item.text.count == Policy.excerptLength)
        #expect(item.text.hasSuffix(TopicPolicy.ellipsis))
        #expect(try item.original(in: value.selection) == long)
        #expect(!value.prompt.contains("原文结尾"))

        // Combining marks can be thousands of bytes despite being one grapheme.
        let oversized = "a" + String(repeating: "\u{301}", count: TopicPolicy.maxPromptBytes / 3)
        let selected = try selection([Document(title: "甲", body: oversized), Document(title: "乙", body: oversized)])
        #expect(oversized.count == 1 && oversized.utf8.count < TopicPolicy.maxPromptBytes)
        #expect(throws: Problem.self) { try TopicPreview(selection: selected, focus: "", includeNotes: false) }
    }

    @Test func staleSelectionsCannotBeUsedWithAnotherMountOrChangedContent() throws {
        let chosen = try selection([note, other])
        let book = chosen.shelf
        var changed = note
        changed.body = "文字已变"
        for current in [
            [], [book, book], [shelf(chosen.documents)],
            [shelf(chosen.documents, replacing: book, mode: .editor)],
            [shelf(chosen.documents, replacing: book, revision: UUID())],
            [shelf(chosen.documents, replacing: book, root: book.library.root.appending(path: "副本"))],
            [shelf([changed, other], replacing: book)], [shelf([other, note], replacing: book)]
        ] {
            #expect(throws: Problem.self) { try chosen.validate(shelves: current) }
        }
        let value = try TopicPreview(selection: chosen, focus: "", includeNotes: false)
        let first = try #require(value.excerpts.first)
        let updated = try TopicSelection(shelf: shelf([changed, other], replacing: book), ids: [note.id, other.id])
        #expect(throws: Problem.self) { try first.original(in: updated) }
    }

    @Test func longOriginalAndLastNonemptyLineRemainAddressable() throws {
        let content = String(repeating: "甲", count: Policy.maxText)
        let original = Source(name: "大段原文.pdf", digest: "fixture", segments: [
            Segment(locator: "第 1 页", text: content)
        ])
        let blankCount = Policy.maxNote - 1
        let document = Document(title: "末行", body: String(repeating: "\n", count: blankCount) + "乙",
                                sources: [original])
        let value = try preview(document, notes: true)
        let line = try #require(value.excerpts.first)
        let segment = try #require(value.excerpts.first { $0.sourceID == original.id })
        #expect(line.position == blankCount)
        #expect(try line.original(in: value.selection) == "乙")
        #expect(try segment.original(in: value.selection) == content)
        #expect(segment.text.count == Policy.excerptLength)

        // A changed tail can be invisible in the truncated prompt.
        var changed = document
        changed.sources = [Source(id: original.id, name: original.name, digest: original.digest, segments: [
            Segment(locator: "第 1 页", text: String(content.dropLast()) + "乙")
        ])]
        let book = shelf([changed, other], replacing: value.selection.shelf)
        let updated = try TopicSelection(shelf: book, ids: [changed.id, other.id])
        #expect(throws: Problem.self) { try segment.original(in: updated) }
    }

    @Test(arguments: [AccessMode.local, .editor, .readOnly, .example])
    func diskCheckRejectsAChangedOrMissingLibrary(_ mode: AccessMode) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var book = try LibraryStore.create(at: root, name: "专题测试")
        book = try LibraryStore.save(note, in: book)
        book = try LibraryStore.save(Document(title: "中间文档", body: "未选择"), in: book)
        book = try LibraryStore.save(other, in: book)
        let selected = try TopicSelection(shelf: Shelf(library: book, mode: mode), ids: [note.id, other.id])
        try selected.verifyOnDisk()
        var changed = other
        changed.body = "另一端修改了正文"
        book = try LibraryStore.save(changed, in: book)
        #expect(throws: Problem.self) { try selected.verifyOnDisk() }
        let refreshed = try TopicSelection(shelf: Shelf(library: book, mode: mode), ids: [note.id, other.id])
        try refreshed.verifyOnDisk()
        try FileManager.default.removeItem(at: root)
        #expect(throws: Problem.self) { try refreshed.verifyOnDisk() }
    }
}
