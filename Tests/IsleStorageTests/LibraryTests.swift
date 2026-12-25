import Foundation
import CoreGraphics
import CoreText
import Testing
import IsleCore
@testable import IsleStorage

struct LibraryTests {
    private let fm = FileManager.default

    private func temporary(_ run: (URL) throws -> Void) throws {
        let parent = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        try run(parent)
    }

    private func copies(in directory: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    @Test func roundtripAndEditMarkdown() throws {
        try temporary { parent in
            let root = parent.appending(path: "资料")
            let fresh = try LibraryStore.create(at: root, name: "个人知识库")
            let original = Document(title: "两家客户/第一次讨论", body: "### 记录\n\n今天的会议纪要。\n")
            let saved = try LibraryStore.save(original, in: fresh)
            let reopened = try LibraryStore.load(at: root)
            #expect(reopened.id == fresh.id)
            #expect(reopened.revision != fresh.revision)
            #expect(reopened.documents == saved.documents)
            var draft = try #require(reopened.documents.first)
            #expect(draft.body == original.body)
            draft.title = "更新后"
            draft.body = "正文已经更新。"
            let revised = try LibraryStore.save(draft, in: reopened)
            #expect(revised.documents.count == 1)
            #expect(revised.documents.first?.id == original.id)
            #expect(revised.documents.first?.body == draft.body)
            let pages = try copies(in: root.appending(path: LibraryFormat.wiki))
            #expect(pages.count == 1)
            let firstPage = try #require(pages.first)
            #expect(try String(contentsOf: firstPage, encoding: .utf8).contains(draft.body))
            #expect(throws: Problem.self) { try LibraryStore.save(original, in: saved) }
            let external = "其他程序编辑的内容"
            try external.write(to: firstPage, atomically: true, encoding: .utf8)
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: revised) }
            #expect(try String(contentsOf: firstPage, encoding: .utf8) == external)
        }
    }

    @Test func deduplicationLookupAndPortableShare() throws {
        try temporary { parent in
            let root = parent.appending(path: "部门库")
            let library = try LibraryStore.create(at: root, name: "实施")
            let first = parent.appending(path: "同一文件名.md")
            let otherDir = parent.appending(path: "其他")
            try fm.createDirectory(at: otherDir, withIntermediateDirectories: false)
            let second = otherDir.appending(path: first.lastPathComponent)
            let body = "第一段\r\n\r\n重启后复核 OK"
            try body.write(to: first, atomically: true, encoding: .utf8)
            try "另一份材料".write(to: second, atomically: true, encoding: .utf8)
            let saved = try LibraryStore.save(Document(title: "案例", body: ""), in: library, importing: [first, first, second])
            let doc = try #require(saved.documents.first)
            #expect(doc.sources.count == 2)
            #expect(doc.sources.first?.id != doc.sources.last?.id)
            #expect(doc.matches("重启后"))
            #expect(doc.matches("ok"))
            let source = try #require(doc.sources.first)
            #expect(source.segments.last?.locator == "第 3 行")
            #expect(try String(contentsOf: first, encoding: .utf8) == body)
            let oldSource = try LibraryStore.sourceURL(source, in: saved)
            #expect(try String(contentsOf: oldSource, encoding: .utf8) == body)
            let afterMerge = try LibraryStore.save(doc, in: saved, importing: [first])
            #expect(afterMerge.documents.first?.sources == doc.sources)
            let unrelated = root.appending(path: ".private")
            try Data("PRIVATE".utf8).write(to: unrelated)
            try Data("untracked".utf8).write(to: root.appending(path: "Sources/untracked"))
            let handoff = parent.appending(path: "共享")
            let exported = try LibraryStore.export(afterMerge, to: handoff)
            #expect(exported.id == afterMerge.id)
            #expect(throws: Problem.self) { try LibraryStore.export(afterMerge, to: handoff) }
            #expect(!fm.fileExists(atPath: handoff.appending(path: ".private").path))
            #expect(try copies(in: handoff.appending(path: Policy.originals)).count == 2)
            let moved = parent.appending(path: "同事重命名后的库")
            try fm.moveItem(at: handoff, to: moved)
            try fm.removeItem(at: root)
            let reopened = try LibraryStore.load(at: moved)
            #expect(reopened.documents == afterMerge.documents)
            let shareSource = try LibraryStore.sourceURL(source, in: reopened)
            #expect(try String(contentsOf: shareSource, encoding: .utf8) == body)
            let index = try String(contentsOf: moved.appending(path: Policy.manifest), encoding: .utf8)
            #expect(!index.contains(parent.path))
            try "手工替换".write(to: shareSource, atomically: true, encoding: .utf8)
            #expect(throws: Problem.self) { try LibraryStore.load(at: moved) }
            #expect(throws: Problem.self) { try LibraryStore.sourceURL(source, in: reopened) }
        }
    }

    @Test func invalidBatchLeavesNothing() throws {
        try temporary { parent in
            let root = parent.appending(path: "空库")
            let original = try LibraryStore.create(at: root, name: "示例")
            let good = parent.appending(path: "好文本.txt")
            let bad = parent.appending(path: "坏文本.txt")
            try Data("好的资料".utf8).write(to: good)
            let note = Document(title: "测试", body: "")
            for invalid in [Data(), Data("   ".utf8), Data([0xff, 0xaa, 0x12]), Data([0x41, 0x00, 0x42]),
                            Data(String(repeating: "a", count: Policy.maxText + 1).utf8)] {
                try invalid.write(to: bad)
                #expect(throws: Problem.self) { try LibraryStore.save(note, in: original, importing: [good, bad]) }
            }
            let link = parent.appending(path: "替身.txt")
            try fm.createSymbolicLink(at: link, withDestinationURL: good)
            #expect(throws: Problem.self) { try LibraryStore.save(note, in: original, importing: [link]) }
            #expect(throws: Problem.self) { try LibraryStore.save(note, in: original, importing: [parent.appending(path: "a.exe")]) }
            #expect(throws: Problem.self) { try LibraryStore.save(note, in: original, importing: Array(repeating: good, count: Policy.maxFiles + 1)) }
            #expect(throws: Problem.self) { try LibraryStore.save(note, in: original) }
            #expect(throws: Problem.self) { try LibraryStore.save(Document(title: "  ", body: "正文"), in: original) }
            #expect(throws: Problem.self) { try LibraryStore.save(Document(title: "主题", body: String(repeating: "a", count: Policy.maxNote + 1)), in: original) }
            #expect(try LibraryStore.load(at: root).revision == original.revision)
            #expect(try copies(in: root.appending(path: Policy.originals)).isEmpty)
            #expect(try copies(in: root.appending(path: LibraryFormat.wiki)).isEmpty)
        }
    }

    @Test func invalidManifestAndDirectoryLinkAreRejected() throws {
        try temporary { parent in
            let root = parent.appending(path: "库")
            let library = try LibraryStore.create(at: root, name: "示例")
            let index = root.appending(path: Policy.manifest)
            let data = try Data(contentsOf: index)
            var manifest = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: data)
            manifest.schema += 1
            try manifest.encoded().write(to: index)
            #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
            try data.write(to: index)
            let wiki = root.appending(path: LibraryFormat.wiki)
            try fm.removeItem(at: wiki)
            try fm.createSymbolicLink(at: wiki, withDestinationURL: parent)
            #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
            #expect(throws: Problem.self) { try LibraryStore.save(Document(title: "测试", body: "正文"), in: library) }
            #expect(try copies(in: parent).count == 1)
        }
    }


    @Test func commitConflictRollsBackOnlyOwnedFiles() throws {
        try temporary { parent in
            let root = parent.appending(path: "库")
            let library = try LibraryStore.create(at: root, name: "示例")
            let imports = [parent.appending(path: "A.txt"), parent.appending(path: "B.txt")]
            for url in imports { try Data(url.lastPathComponent.utf8).write(to: url) }
            let folder = root.appending(path: Policy.originals)
            let names = imports.map { LibraryFormat.sha(Data($0.lastPathComponent.utf8)) + ".txt" }.sorted()
            // The first blob will already be on disk when the second one collides.
            let collision = folder.appending(path: try #require(names.last))
            let unrelated = Data("existing file".utf8)
            try unrelated.write(to: collision)
            let draft = Document(title: "批量", body: "")
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: library, importing: imports) }
            #expect(try copies(in: folder).map(\.lastPathComponent) == [collision.lastPathComponent])
            #expect(try Data(contentsOf: collision) == unrelated)
            #expect(try LibraryStore.load(at: root).revision == library.revision)
            try fm.removeItem(at: collision)
            // A complete unreferenced blob left by an interrupted process may be reused by digest.
            let bytes = try Data(contentsOf: imports[0])
            try bytes.write(to: folder.appending(path: LibraryFormat.sha(bytes) + ".txt"))
            let saved = try LibraryStore.save(draft, in: library, importing: imports)
            #expect(saved.documents.first?.sources.count == 2)
            #expect(try copies(in: folder).count == 2)
        }
    }

    @Test func directoryLockAndFailedCreationAreRecoverable() throws {
        try temporary { parent in
            let root = parent.appending(path: "新建")
            let writer = try LibraryFiles(root, writing: true, fresh: true)
            try withExtendedLifetime(writer) {
                try writer.add(Data("test".utf8), to: "\(LibraryFormat.wiki)/draft.md")
                #expect(throws: Problem.self) { try LibraryFiles(root, writing: true) }
                #expect(throws: Problem.self) { try LibraryFiles(root) }
            }
        }
        try temporary { parent in
            let root = parent.appending(path: "中断")
            func interrupted() throws {
                let folder = try LibraryFiles(root, writing: true, fresh: true)
                try folder.add(Data("uncommitted".utf8), to: "\(LibraryFormat.wiki)/draft.md")
                throw Problem("模拟提交中断")
            }
            #expect(throws: Problem.self) { try interrupted() }
            #expect(!fm.fileExists(atPath: root.path))
            let recovered = try LibraryStore.create(at: root, name: "恢复")
            #expect(recovered.documents.isEmpty)
            // Initialization failed after taking the lock. A second writer must work immediately.
            #expect(throws: Problem.self) { try LibraryStore.create(at: root, name: "冲突") }
            let updated = try LibraryStore.save(Document(title: "新文档", body: "重试"), in: recovered)
            #expect(updated.documents.count == 1)
        }
    }

    @Test func rejectsOversizeHardLinkAndForgedMetadata() throws {
        try temporary { parent in
            let root = parent.appending(path: "上限")
            let library = try LibraryStore.create(at: root, name: "容量校验")
            let text = parent.appending(path: "输入.txt")
            let draft = Document(title: "验证", body: String(repeating: "字", count: Policy.maxNote))
            try Data("test".utf8).write(to: text)
            let handle = try FileHandle(forWritingTo: text)
            try handle.truncate(atOffset: UInt64(Policy.maxBytes + 1))
            try handle.close()
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: library, importing: [text]) }
            try Data(String(repeating: "行\n", count: Policy.maxSegments + 1).utf8).write(to: text)
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: library, importing: [text]) }
            try Data(String(repeating: "行\n", count: Policy.maxSegments).utf8).write(to: text)
            let saved = try LibraryStore.save(draft, in: library, importing: [text])
            let source = try #require(saved.documents.first?.sources.first)
            #expect(source.segments.count == Policy.maxSegments)
            let file = try LibraryStore.sourceURL(source, in: saved)
            let hardLink = parent.appending(path: "额外链接.txt")
            try fm.linkItem(at: file, to: hardLink)
            #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
            try fm.removeItem(at: hardLink)
            let index = root.appending(path: Policy.manifest)
            let metadata = try String(contentsOf: index, encoding: .utf8)
            try metadata.replacingOccurrences(of: source.digest, with: "../untrusted").write(to: index, atomically: true, encoding: .utf8)
            #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
        }
    }



    @Test func subsetShareIsIndependentAndContainsOnlySelectedData() throws {
        try temporary { parent in
            let root = parent.appending(path: "主库")
            let shared = parent.appending(path: "共用.txt")
            let hidden = parent.appending(path: "内部报价.txt")
            try Data("工单状态".utf8).write(to: shared)
            try Data("内部报价".utf8).write(to: hidden)
            let initial = try LibraryStore.create(at: root, name: "主库")
            let first = try LibraryStore.save(Document(title: "可分享案例", body: "处理成功"), in: initial, importing: [shared])
            let one = try #require(first.documents.first)
            let second = try LibraryStore.save(Document(title: "不公开", body: "私有正文"), in: first, importing: [shared, hidden])
            let restricted = try #require(second.documents.first)
            let source = try #require(restricted.sources.last)
            let library = try LibraryStore.save(Document(title: "补充说明", body: "只含正文"), in: second)
            let extra = try #require(library.documents.first)
            let target = parent.appending(path: "分享")
            #expect(throws: Problem.self) { try LibraryStore.export(library, to: target, including: []) }
            #expect(throws: Problem.self) { try LibraryStore.export(library, to: target, including: [one.id, UUID()]) }
            #expect(throws: Problem.self) { try LibraryStore.export(first, to: target, including: [one.id]) }
            #expect(!fm.fileExists(atPath: target.path))

            let copied = try LibraryStore.export(library, to: target, including: [one.id, extra.id])
            let reopened = try LibraryStore.load(at: target)
            #expect(copied.id == reopened.id)
            #expect(copied.id != library.id)
            #expect(copied.revision != library.revision)
            #expect(copied.documents == [extra, one])
            #expect(copied.documents == reopened.documents)
            #expect(try copies(in: target.appending(path: LibraryFormat.wiki)).count == 2)
            #expect(try copies(in: target.appending(path: Policy.originals)).count == 1)
            let exposed = try String(contentsOf: target.appending(path: Policy.manifest), encoding: .utf8)
            for excluded in [restricted.title, restricted.id.uuidString, source.name, source.digest, source.id.uuidString] {
                #expect(!exposed.contains(excluded))
            }
            #expect(throws: Problem.self) { try LibraryStore.sourceURL(source, in: reopened) }
            let all = try LibraryStore.export(library, to: parent.appending(path: "全选"), including: Set(library.documents.map(\.id)))
            #expect(all.id != library.id)
            #expect(all.documents == library.documents)
            let previous = try LibraryStore.load(at: root)
            #expect(previous.revision == library.revision)
            #expect(previous.documents == library.documents)
        }
    }

    @Test func removeShareAndRestoreAfterFurtherEdits() throws {
        try temporary { parent in
            let root = parent.appending(path: "工作")
            let backup = parent.appending(path: "回收")
            let publicFile = parent.appending(path: "共用稿.md")
            let privateFile = parent.appending(path: "待移除的原件.txt")
            let privateContent = "仅本人阅读的文档内容"
            try Data("共用部分".utf8).write(to: publicFile)
            try Data(privateContent.utf8).write(to: privateFile)
            let library = try LibraryStore.create(at: root, name: "工作")
            let one = try LibraryStore.save(Document(title: "公开笔记", body: "公开内容"), in: library, importing: [publicFile])
            let both = try LibraryStore.save(Document(title: "私有笔记", body: privateContent), in: one, importing: [publicFile, privateFile])
            let removing = try #require(both.documents.first)
            let exclusive = try #require(removing.sources.last)
            let originalCopy = try LibraryStore.sourceURL(exclusive, in: both)
            let reduced = try LibraryStore.remove(removing, from: both, backupAt: backup)
            #expect(reduced.documents == one.documents)
            #expect(try LibraryStore.load(at: backup).documents == [removing])
            #expect(try LibraryStore.load(at: root).documents == one.documents)
            #expect(!fm.fileExists(atPath: originalCopy.path))
            #expect(try String(contentsOf: privateFile, encoding: .utf8) == privateContent)
            #expect(try copies(in: root.appending(path: LibraryFormat.wiki)).count == 1)
            #expect(try copies(in: root.appending(path: Policy.originals)).count == 1)
            let shared = try LibraryStore.export(reduced, to: parent.appending(path: "交接"))
            #expect(shared.documents == one.documents)
            #expect(try copies(in: shared.root.appending(path: Policy.originals)).count == 1)
            #expect(try copies(in: shared.root.appending(path: LibraryFormat.wiki)).count == 1)
            let handoff = try String(contentsOf: shared.root.appending(path: Policy.manifest), encoding: .utf8)
            #expect(!handoff.contains(exclusive.digest))
            #expect(!handoff.contains(removing.title))
            let withNewerData = try LibraryStore.save(Document(title: "后续编辑", body: "新记录"), in: reduced)
            #expect(throws: Problem.self) { try LibraryStore.restore(from: backup, in: reduced) }
            let restored = try LibraryStore.restore(from: backup, in: withNewerData)
            #expect(restored.id == library.id)
            #expect(restored.documents == [removing] + withNewerData.documents)
            #expect(try LibraryStore.load(at: root).documents == restored.documents)
            #expect(try copies(in: root.appending(path: Policy.originals)).count == 2)
            #expect(try LibraryStore.load(at: backup).documents == [removing])
            #expect(throws: Problem.self) { try LibraryStore.restore(from: backup, in: restored) }
        }
    }

    @Test func removalRejectsInvalidBackupOrChangedDocument() throws {
        try temporary { parent in
            let root = parent.appending(path: "库")
            let fresh = try LibraryStore.create(at: root, name: "测试")
            let note = Document(title: "原文", body: "确认")
            let library = try LibraryStore.save(note, in: fresh)
            let doc = try #require(library.documents.first)
            let backup = parent.appending(path: "被占用")
            let other = try LibraryStore.create(at: backup, name: "独立库")
            #expect(throws: Problem.self) { try LibraryStore.remove(doc, from: library, backupAt: backup) }
            #expect(throws: Problem.self) { try LibraryStore.remove(doc, from: library, backupAt: root.appending(path: "回收")) }
            #expect(throws: Problem.self) { try LibraryStore.remove(doc, from: library, backupAt: root.appending(path: "Wiki/回收")) }
            #expect(try LibraryStore.load(at: root).revision == library.revision)
            let newBackup = parent.appending(path: "恢复")
            let revised = try LibraryStore.save(Document(id: note.id, title: note.title, body: "其他人修订"), in: library)
            #expect(throws: Problem.self) { try LibraryStore.remove(doc, from: revised, backupAt: newBackup) }
            #expect(throws: Problem.self) { try LibraryStore.remove(doc, from: library, backupAt: newBackup) }
            #expect(!fm.fileExists(atPath: newBackup.path))
            let actual = try #require(revised.documents.first)
            let reduced = try LibraryStore.remove(actual, from: revised, backupAt: newBackup)
            #expect(reduced.documents.isEmpty)
            #expect(throws: Problem.self) { try LibraryStore.restore(from: newBackup, in: other) }
            let backupFile = try #require(copies(in: newBackup.appending(path: LibraryFormat.wiki)).first)
            try Data("有外部修改".utf8).write(to: backupFile)
            #expect(throws: Problem.self) { try LibraryStore.restore(from: newBackup, in: reduced) }
            #expect(try LibraryStore.load(at: root).documents.isEmpty)
        }
    }

    @Test func pdfPageReferenceAndEmptyScan() throws {
        try temporary { parent in
            let draft = Document(title: "发布日志", body: "")
            let pdfURL = parent.appending(path: "原文.pdf")
            for withText in [false, true] {
                let root = parent.appending(path: UUID().uuidString)
                let library = try LibraryStore.create(at: root, name: "示例")
                var bounds = CGRect(x: 0, y: 0, width: 300, height: 300)
                let context = try #require(CGContext(pdfURL as CFURL, mediaBox: &bounds, nil))
                context.beginPDFPage(nil)
                context.endPDFPage()
                context.beginPDFPage(nil)
                if withText {
                    context.textPosition = CGPoint(x: 20, y: 100)
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "PaperIsle") as CFAttributedString)
                    CTLineDraw(line, context)
                }
                context.endPDFPage()
                context.closePDF()
                let saved = try LibraryStore.save(draft, in: library, importing: [pdfURL])
                if withText {
                    let segment = try #require(saved.documents.first?.sources.first?.segments.first)
                    #expect(segment.locator == "第 2 页")
                    #expect(segment.text.contains("PaperIsle"))
                    #expect(try LibraryStore.usage(of: saved).schema == Policy.schema)
                } else {
                    let source = try #require(saved.documents.first?.sources.first)
                    #expect(source.segments.isEmpty)
                    #expect(try LibraryStore.usage(of: saved).schema == Policy.scanSchema)
                }
            }
        }
    }
}
