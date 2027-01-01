import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import zlib
@testable import IsleCore
@testable import IsleStorage

struct AttachmentTests {
    private let fm = FileManager.default
    private let document = """
    <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
      <w:body><w:p><w:r><w:t>部门</w:t></w:r><w:r><w:t>手册</w:t></w:r></w:p>
        <w:p><w:del><w:r><w:t>已删除</w:t></w:r></w:del><w:r><w:t>验收标准</w:t></w:r></w:p></w:body>
    </w:document>
    """

    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try body(root)
    }

    /// Build a tiny independent OOXML ZIP fixture in memory, including raw DEFLATE.
    private func archive(_ main: String, type: String, body: String,
                         extra: [(String, String)] = [], deflate: Bool = true) throws -> Data {
        let types = """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Override PartName="/\(main)" ContentType="application/vnd.openxmlformats-officedocument.\(type).main+xml"/>
        </Types>
        """
        func short(_ value: Int) -> Data {
            var little = UInt16(value).littleEndian
            return withUnsafeBytes(of: &little) { Data($0) }
        }
        func long(_ value: Int) -> Data {
            var little = UInt32(value).littleEndian
            return withUnsafeBytes(of: &little) { Data($0) }
        }
        let parts = [("[Content_Types].xml", types), (main, body)] + extra
        var payload = Data(), central = Data()
        for (path, content) in parts {
            let bytes = Data(content.utf8), name = Data(path.utf8), offset = payload.count
            let checksum = bytes.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            let packed = deflate ? try (bytes as NSData).compressed(using: .zlib) as Data : bytes
            var fields = short(20) + short(0) + short(deflate ? 8 : 0) + long(0)
            fields.append(long(Int(checksum)) + long(packed.count) + long(bytes.count))
            fields.append(short(name.count) + short(0))
            payload.append(long(0x04034b50) + fields + name + packed)
            central.append(long(0x02014b50) + short(20) + fields)
            central.append(long(0) + short(0) + long(0) + long(offset) + name)
        }
        var end = long(0x06054b50) + long(0) + short(parts.count) + short(parts.count)
        end.append(long(central.count) + long(payload.count) + short(0))
        return payload + central + end
    }

    private func word(_ text: String, extra: [(String, String)] = [], deflate: Bool = true) throws -> Data {
        try archive("word/document.xml", type: "wordprocessingml.document", body: text, extra: extra, deflate: deflate)
    }

    private func wordWithTextBox(_ contents: String, before: String = "", after: String = "",
                                 following: String = "") throws -> Data {
        try word("""
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
                    xmlns:v="urn:schemas-microsoft-com:vml">
          <w:body><w:p>
            <w:r><w:t>\(before)</w:t></w:r>
            <w:r><w:pict><v:shape><v:textbox><w:txbxContent>
              \(contents)
            </w:txbxContent></v:textbox></v:shape></w:pict></w:r>
            <w:r><w:t>\(after)</w:t></w:r>
          </w:p>\(following)</w:body>
        </w:document>
        """)
    }

    private func image(_ type: UTType) throws -> Data {
        let bytes = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                             bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(dest))
        return bytes as Data
    }

    @Test func extractsWordParagraphsAndRejectsTypeConfusionAndDamage() throws {
        for compressed in [true, false] {
            let bytes = try word(document, deflate: compressed)
            let actual = try LibraryFormat.segments(bytes, ext: "docx")
            #expect(actual.map(\.text) == ["部门手册", "验收标准"])
            #expect(actual.map(\.locator) == ["第 1 段", "第 2 段"])
            #expect(throws: Problem.self) { try LibraryFormat.segments(bytes, ext: "pptx") }
            #expect(throws: Problem.self) { try LibraryFormat.segments(Data(bytes.dropLast()), ext: "docx") }
            var corrupt = bytes
            corrupt[55] ^= 1
            #expect(throws: Problem.self) { try LibraryFormat.segments(corrupt, ext: "docx") }
        }
        for name in ["../secret.xml", "word/vbaProject.bin", "word/activeX/activeX1.bin", "Word/Document.XML"] {
            let file = try word(document, extra: [(name, "invalid")])
            #expect(throws: Problem.self) { try LibraryFormat.segments(file, ext: "docx") }
        }
        for bad in ["<!DOCTYPE document>" + document, String(document.dropLast(10)), "<document/>"] {
            let file = try word(bad)
            #expect(throws: Problem.self) { try LibraryFormat.segments(file, ext: "docx") }
        }
    }

    @Test("Word 文本框独立成段，正文前后衔接，空段和删除修订不生成原文")
    func wordTextBoxesKeepOpeningOrder() throws {
        let contents = """
        <w:p><w:r><w:t>框内</w:t><w:tab/><w:t>甲</w:t></w:r></w:p>
        <w:p/>
        <w:p><w:del><w:r><w:t>已删除</w:t></w:r></w:del>
          <w:moveFrom><w:r><w:t>已移走</w:t></w:r></w:moveFrom>
          <w:r><w:t>框内乙</w:t></w:r></w:p>
        """
        let bytes = try wordWithTextBox(contents, before: "正文前", after: "正文后",
                                        following: "<w:p><w:r><w:t>下一段</w:t></w:r></w:p>")
        let rows = try LibraryFormat.segments(bytes, ext: "docx")
        #expect(rows == [
            Segment(locator: "第 1 段", text: "正文前正文后"),
            Segment(locator: "第 2 段", text: "框内 甲"),
            Segment(locator: "第 4 段", text: "框内乙"),
            Segment(locator: "第 5 段", text: "下一段")
        ])
        let onlyBox = try wordWithTextBox("<w:p><w:r><w:t>独立文字</w:t></w:r></w:p>")
        let single = try LibraryFormat.segments(onlyBox, ext: "docx")
        #expect(single == [Segment(locator: "第 2 段", text: "独立文字")])
    }

    @Test("Word 嵌套段落共用段数、字符数和 UTF-8 字节限制")
    func wordTextBoxBudgets() throws {
        let paragraph = "<w:p><w:r><w:t>甲</w:t></w:r></w:p>"
        let full = String(repeating: paragraph, count: Policy.maxSegments)
        let valid = try wordWithTextBox(full)
        let rows = try LibraryFormat.segments(valid, ext: "docx")
        let rowCount = rows.count
        #expect(rowCount == Policy.maxSegments)
        let tooMany = try wordWithTextBox(full, after: "乙")
        #expect(throws: Problem.self) { _ = try LibraryFormat.segments(tooMany, ext: "docx") }
        let tooLong = try wordWithTextBox(paragraph, before: String(repeating: "a", count: Policy.maxText))
        #expect(throws: Problem.self) { _ = try LibraryFormat.segments(tooLong, ext: "docx") }
        let mark = "a\u{301}\u{301}"
        let body = String(repeating: mark, count: Policy.maxRecord / mark.utf8.count)
        let characters = body.count, bytes = body.utf8.count
        #expect(characters < Policy.maxText && bytes <= Policy.maxRecord)
        let tooLarge = try wordWithTextBox("<w:p><w:r><w:t>\(mark)</w:t></w:r></w:p>", after: body)
        #expect(throws: Problem.self) { _ = try LibraryFormat.segments(tooLarge, ext: "docx") }
    }

    private enum StoredWord {
        static let name = "说明.docx", library = "资料", note = "正文", second = "另一篇", copy = "副本"
        static let folder = "归档", backup = "回收", publication = "发布"
        static let inner = "内段"
        static let paragraph = "<w:p><w:r><w:t>\(inner)</w:t></w:r></w:p>"
        static let lost = "<w:p><w:r><w:t>a</w:t></w:r><w:pict><w:txbxContent><w:p/></w:txbxContent></w:pict></w:p>"
        static let outer = String(repeating: "a", count: Policy.maxText)
    }

    @Test("旧库的嵌套段落补全后超限时仍能重开、校验和导出，同一原件重新导入仍受限")
    func wordStoredCompatibility() throws {
        typealias F = StoredWord
        try fixture { base in
            let input = base.appending(path: F.name)
            let bytes = try wordWithTextBox(F.paragraph, before: F.outer)
            try word(document).write(to: input)
            let library = try LibraryStore.create(at: base.appending(path: F.library), name: F.library)
            let note = Document(title: F.note, body: F.note)
            let saved = try LibraryStore.save(note, in: library, importing: [input])
            try bytes.write(to: input)
            let manifestURL = saved.root.appending(path: Policy.manifest)
            var manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: manifestURL))
            let index = try #require(manifest.documents.firstIndex { $0.id == note.id })
            // Reconstruct an old, digest-verified library without relaxing import validation.
            func replaceStoredFile(_ data: Data) throws {
                let source = Source(name: F.name, digest: LibraryFormat.sha(data), segments: [])
                let item = LibraryFormat.Original(source)
                manifest.documents[index].sources = [item]
                try manifest.validate()
                try data.write(to: saved.root.appending(path: item.path))
                try manifest.encoded().write(to: manifestURL, options: .atomic)
            }
            try replaceStoredFile(bytes)
            let reopened = try LibraryStore.load(at: saved.root)
            let attached = try #require(reopened.documents.first?.sources.first)
            #expect(attached.segments.contains { $0.text == F.inner })
            #expect(try LibraryAudit.inspect(at: saved.root).findings.isEmpty)
            let copy = try LibraryStore.export(reopened, to: base.appending(path: F.copy))
            let copyMatches = try LibraryStore.load(at: copy.root).documents == reopened.documents
            #expect(copyMatches)
            #expect(throws: Problem.self) { _ = try LibraryStore.inspectImport(input) }
            let other = Document(title: F.second, body: F.second)
            #expect(throws: Problem.self) { _ = try LibraryStore.save(other, in: reopened, importing: [input]) }
            let clean = try LibraryStore.create(at: base.appending(path: F.second), name: F.second)
            #expect(throws: Problem.self) { _ = try LibraryStore.save(other, in: clean, importing: [input]) }
            try replaceStoredFile(wordWithTextBox(F.paragraph, before: F.outer, following: "<w:p>"))
            #expect(throws: Problem.self) { _ = try LibraryStore.load(at: saved.root) }
            try replaceStoredFile(wordWithTextBox(F.paragraph, after: F.outer))
            #expect(throws: Problem.self) { _ = try LibraryStore.load(at: saved.root) }
        }
    }

    private func sharedWordLibrary(fillIndex: Bool = false, original: Data? = nil,
                                   _ run: (URL, Library, Data) throws -> Void) throws {
        typealias F = StoredWord
        typealias Format = LibraryFormat
        try fixture { base in
            let library = try LibraryStore.create(at: base.appending(path: F.library), name: F.library)
            let marker = library.root.appending(path: Policy.manifest)
            var manifest = try Format.Manifest.validated(Data(contentsOf: marker))
            manifest.schema = Policy.attachmentSchema
            manifest.folders = []
            let paragraph = "<w:p><w:r><w:t>\(F.inner)</w:t></w:r><w:pict><w:txbxContent><w:p/></w:txbxContent></w:pict></w:p>"
            let data = try original ?? wordWithTextBox(String(repeating: paragraph, count: Policy.maxSegments))
            let count = Format.maxLibrarySegments / Policy.maxSegments
            func appendReferences(_ bytes: Data, count: Int) throws {
                let digest = Format.sha(bytes)
                for index in 0..<count {
                    let original = Source(name: F.name, digest: digest, segments: [])
                    let note = Document(title: F.note + String(manifest.documents.count), body: F.note, sources: [original])
                    let markdown = try Format.Page.markdown(note)
                    let page = Format.Page(note, markdown: markdown)
                    if index == .zero { try bytes.write(to: library.root.appending(path: Format.Original(original).path)) }
                    try markdown.write(to: library.root.appending(path: page.path))
                    manifest.documents.append(page)
                }
            }
            try appendReferences(data, count: count + 1)
            if fillIndex {
                let plain = String(repeating: F.paragraph, count: Policy.maxSegments)
                try appendReferences(wordWithTextBox("<w:p/>", following: plain), count: count)
            }
            try manifest.validate()
            try manifest.encoded().write(to: marker, options: .atomic)
            let reopened = try LibraryStore.load(at: library.root)
            try run(base, reopened, data)
        }
    }

    @Test("旧 Word 索引段落更少但字节更多时可开库、选读、分享和撤销删除")
    func crossedWordBudgets() throws {
        typealias F = StoredWord
        // The old reader counted the first text box twice and discarded every
        // subsequent one-byte outer paragraph. Both versions fit individually.
        let remaining = Policy.maxSegments - 1
        let inner = String(repeating: F.inner, count: remaining / F.inner.utf8.count + 1)
        let xml = "<w:p><w:r><w:t>\(inner)</w:t></w:r></w:p>"
        let data = try wordWithTextBox(xml, following: String(repeating: F.lost, count: remaining))
        let complete = try LibraryFormat.segments(data, ext: OfficeFormat.word.rawValue)
        let count = complete.count
        let bytes = complete.reduce(0) { $0 + $1.text.utf8.count }
        try #require(count == Policy.maxSegments && bytes < inner.utf8.count * 2)

        try sharedWordLibrary(original: data) { base, library, _ in
            var note = try #require(library.documents.first)
            let source = try #require(note.sources.first)
            let found = source.segments.contains { $0.text == inner }
            #expect(found && note.matches(F.inner))
            #expect(try LibraryAudit.inspect(at: library.root).findings.isEmpty)
            let selected = try LibraryStore.loadSelection(in: library, ids: [note.id])
            let matches = selected.documents == [note]
            #expect(matches)

            let copy = try LibraryStore.export(library, to: base.appending(path: F.copy), including: [note.id])
            let exported = try LibraryStore.load(at: copy.root)
            let full = exported.documents.first?.sources.first?.segments == complete
            let copyMatches = copy.documents == exported.documents
            #expect(full && copyMatches)

            note.body = F.second
            let saved = try LibraryStore.save(note, in: library)
            let checked = try LibraryStore.load(at: saved.root)
            let savedMatches = checked.documents == saved.documents
            #expect(savedMatches)
            let current = try #require(checked.documents.first { $0.id == note.id })
            let backup = base.appending(path: F.backup)
            let smaller = try LibraryStore.remove(current, from: checked, backupAt: backup)
            let restoredFull = smaller.documents.first?.sources.first?.segments == complete
            #expect(restoredFull)
            let restored = try LibraryStore.restore(from: backup, in: smaller)
            let restoredMatches = restored.documents == checked.documents
            let reopens = try LibraryStore.load(at: restored.root).documents == restored.documents
            #expect(restoredMatches && reopens)
        }
    }

    @Test("对照整库选读沿用兼容 Word 索引，独立选读完整提取，原件变动禁止导出")
    func selectionWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, library, _ in
            let note = try #require(library.documents.first)
            let source = try #require(note.sources.first)
            let reader: any LibraryReading.Type = LibraryStore.self
            let checked = try reader.loadSelection(in: library, ids: [note.id])
            let matches = checked.documents == [note]
            let priorCount = source.segments.count
            #expect(matches && priorCount == .zero)
            let independent = try LibraryStore.loadSelection(at: library.root, ids: [note.id])
            let count = independent.documents.first?.sources.first?.segments.count
            #expect(count == Policy.maxSegments)

            let parent = base.appending(path: F.copy, directoryHint: .isDirectory)
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            let plan = try PortableMarkdown(note, in: library)
            let output = try plan.export(to: parent, excluding: [])
            let text = try String(contentsOf: output.appending(path: plan.markdown), encoding: .utf8)
            #expect(text == note.body)

            let changed = base.appending(path: F.second, directoryHint: .isDirectory)
            try fm.createDirectory(at: changed, withIntermediateDirectories: false)
            let path = library.root.appending(path: LibraryFormat.Original(source).path)
            try word(document).write(to: path, options: .atomic)
            #expect(throws: Problem.self) { _ = try reader.loadSelection(in: library, ids: [note.id]) }
            #expect(throws: Problem.self) { _ = try plan.export(to: changed, excluding: []) }
            #expect(try fm.contentsOfDirectory(atPath: changed.path).isEmpty)
        }
    }

    @Test("还原文档和替换历史版本按合并后的 Word 索引检查容量")
    func recoveredWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, library, _ in
            let note = try #require(library.documents.first)
            let source = try #require(note.sources.first)
            func pageDigest(at root: URL) throws -> String {
                let marker = try Data(contentsOf: root.appending(path: Policy.manifest))
                let manifest = try LibraryFormat.Manifest.validated(marker)
                let digest = manifest.documents.first { $0.id == note.id }?.digest
                return try #require(digest)
            }
            let originalDigest = try pageDigest(at: library.root)
            let backup = base.appending(path: F.backup)
            let smaller = try LibraryStore.remove(note, from: library, backupAt: backup)
            let count = smaller.documents.first?.sources.first?.segments.count
            try #require(count == Policy.maxSegments)
            let restored = try LibraryStore.restore(from: backup, in: smaller)
            let restoredMatches = restored.documents == library.documents
            let reopens = try LibraryStore.load(at: restored.root).documents == restored.documents
            #expect(restoredMatches && reopens)
            #expect(try pageDigest(at: restored.root) == originalDigest)
            #expect(try pageDigest(at: backup) == originalDigest)

            let copy = base.appending(path: F.copy)
            _ = try LibraryStore.export(restored, to: copy, including: [note.id])
            let history = try LibraryStore.load(at: copy)
            let detached = try LibraryStore.save(note, in: restored, removing: [source.id])
            let replaced = try LibraryStore.replaceDocument(note.id, in: detached, from: history)
            let referencesMatch = replaced.documents.map(\.sources) == library.documents.map(\.sources)
            let replacementReopens = try LibraryStore.load(at: replaced.root).documents == replaced.documents
            #expect(referencesMatch && replacementReopens)
            #expect(try pageDigest(at: replaced.root) == originalDigest)
            #expect(try pageDigest(at: copy) == originalDigest)

            let stillFull = try LibraryStore.replaceDocument(note.id, in: replaced, from: history)
            let stillCompatible = stillFull.documents.map(\.sources) == library.documents.map(\.sources)
            #expect(stillCompatible)
            #expect(try pageDigest(at: stillFull.root) == originalDigest)
        }
    }

    @Test("历史版本替换释放容量时，生成页和重开的 Word 索引均恢复完整摘录")
    func replacementReleasesWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, library, _ in
            let note = try #require(library.documents.first)
            let copy = try LibraryStore.export(library, to: base.appending(path: F.copy), including: [note.id])
            let archived = try #require(copy.documents.first)
            let source = try #require(archived.sources.first)
            let input = base.appending(path: F.name)
            try wordWithTextBox("<w:p/>", before: F.inner).write(to: input)
            let history = try LibraryStore.save(archived, in: copy, importing: [input], removing: [source.id])
            let historyMarker = history.root.appending(path: Policy.manifest)
            let before = try Data(contentsOf: historyMarker)
            let replaced = try LibraryStore.replaceDocument(note.id, in: library, from: history)
            let reopened = try LibraryStore.load(at: library.root)
            let restored = try #require(reopened.documents.first { $0.id == note.id })
            let matches = reopened.documents == replaced.documents
            let incomingTextMatches = restored.sources.first?.segments.map(\.text) == [F.inner]
            let retainedCount = reopened.documents.last?.sources.first?.segments.count
            #expect(matches && incomingTextMatches && retainedCount == Policy.maxSegments)

            let marker = try Data(contentsOf: library.root.appending(path: Policy.manifest))
            let manifest = try LibraryFormat.Manifest.validated(marker)
            let actual = manifest.documents.first { $0.id == note.id }?.digest
            let expected = try LibraryFormat.sha(LibraryFormat.Page.markdown(restored))
            #expect(actual == expected)
            let historyUnchanged = try Data(contentsOf: historyMarker) == before
            let historyReopens = try LibraryStore.load(at: history.root).documents == history.documents
            #expect(historyUnchanged && historyReopens)
        }
    }

    @Test("分享和文件夹发布的 Word 预览等于目标库重开结果，文件夹可原样还原")
    func projectedWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, library, _ in
            let note = try #require(library.documents.first)
            let copy = try LibraryStore.export(library, to: base.appending(path: F.copy), including: [note.id])
            let copyCount = copy.documents.first?.sources.first?.segments.count
            let copyReopens = try LibraryStore.load(at: copy.root).documents == copy.documents
            #expect(copyCount == Policy.maxSegments && copyReopens)

            let folder = LibraryFolder(name: F.folder)
            let created = try LibraryStore.organize(.create(folder), in: library)
            let moved = try LibraryStore.organize(.moveDocuments([note.id], folder.id), in: created)
            let destination = base.appending(path: F.publication, directoryHint: .isDirectory)
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            let plan = try LibraryStore.planPublication(moved, folderID: folder.id, to: destination,
                                                        targetID: UUID(), expectedRevision: nil)
            let previewCount = plan.preview.documents.first?.sources.first?.segments.count
            let published = try LibraryStore.publish(plan)
            let previewMatches = plan.preview.documents == published.documents
            let publicationReopens = try LibraryStore.load(at: destination).documents == published.documents
            #expect(previewCount == Policy.maxSegments && previewMatches && publicationReopens)

            let backup = base.appending(path: F.backup)
            let smaller = try LibraryStore.removeFolder(folder.id, from: moved, backupAt: backup)
            let restored = try LibraryStore.restoreFolder(from: backup, in: smaller, expectedID: folder.id)
            let matches = restored.documents == moved.documents
            let reopens = try LibraryStore.load(at: restored.root).documents == restored.documents
            #expect(matches && reopens)
        }
    }

    @Test("已验证的 Word 备份合并后仍超限则拒绝还原，保留现有库和备份")
    func oversizedWordRecovery() throws {
        typealias F = StoredWord
        try sharedWordLibrary(fillIndex: true) { base, mixed, _ in
            let fixed = mixed.documents.filter { $0.sources.first?.segments.count == Policy.maxSegments }
            let library = try LibraryStore.export(mixed, to: base.appending(path: F.copy), including: Set(fixed.map(\.id)))
            let original = try #require(library.documents.last)
            let backup = base.appending(path: F.backup)
            let smaller = try LibraryStore.remove(original, from: library, backupAt: backup)
            let input = base.appending(path: F.name)
            let full = String(repeating: F.paragraph, count: Policy.maxSegments)
            try wordWithTextBox(full).write(to: input)
            let extra = Document(title: F.second, body: F.second)
            let filled = try LibraryStore.save(extra, in: smaller, importing: [input])
            let marker = filled.root.appending(path: Policy.manifest)
            let before = try Data(contentsOf: marker)
            #expect(throws: Problem.self) { _ = try LibraryStore.restore(from: backup, in: filled) }
            let unchanged = try Data(contentsOf: marker) == before
            let reopens = try LibraryStore.load(at: filled.root).documents == filled.documents
            let backupIntact = try LibraryStore.load(at: backup).documents == [original]
            #expect(unchanged && reopens && backupIntact)
        }
    }

    @Test("重复导入旧版索引中已有的 Word 仍按完整提取量核算累计上限")
    func repeatedWordImportUsesFullBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary(fillIndex: true) { base, library, data in
            let firstCount = library.documents.first?.sources.first?.segments.count
            let lastCount = library.documents.last?.sources.first?.segments.count
            try #require(firstCount == .zero)
            try #require(lastCount == Policy.maxSegments)
            let input = base.appending(path: F.name)
            try data.write(to: input)
            let note = Document(title: F.second, body: F.second)
            #expect(throws: Problem.self) { _ = try LibraryStore.save(note, in: library, importing: [input]) }
            let revisionUnchanged = try LibraryStore.load(at: library.root).revision == library.revision
            #expect(revisionUnchanged)
        }
    }

    @Test("历史库共享 Word 的累计索引超限时复查旧预算，移除引用后恢复完整检索")
    func sharedWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, reopened, data in
            let note = try #require(reopened.documents.first)
            let source = try #require(note.sources.first)
            let sourceCount = source.segments.count
            #expect(sourceCount == .zero)
            #expect(try LibraryAudit.inspect(at: reopened.root).findings.isEmpty)
            let smaller = try LibraryStore.save(note, in: reopened, removing: [source.id])
            let restoredCount = smaller.documents.last?.sources.first?.segments.count
            #expect(restoredCount == Policy.maxSegments)
            let full = try LibraryStore.load(at: smaller.root)
            let documentsMatch = full.documents == smaller.documents
            #expect(documentsMatch)
            let input = base.appending(path: F.name)
            try data.write(to: input)
            let extra = Document(title: F.second, body: F.second)
            #expect(throws: Problem.self) { _ = try LibraryStore.save(extra, in: full, importing: [input]) }
            let revisionUnchanged = try LibraryStore.load(at: full.root).revision == full.revision
            #expect(revisionUnchanged)
        }
    }

    @Test("旧索引库导入恰好满段数的新版文本框后能重开，超限导入仍拒绝且不改变清单")
    func mixedWordBudget() throws {
        typealias F = StoredWord
        try sharedWordLibrary { base, reopened, _ in
            let input = base.appending(path: F.name)
            let note = Document(title: F.second, body: F.second)
            let full = String(repeating: F.paragraph, count: Policy.maxSegments)
            // The legacy parser also emits the last inner paragraph as the outer one.
            try wordWithTextBox(full).write(to: input)
            let saved = try LibraryStore.save(note, in: reopened, importing: [input])
            let checked = try LibraryStore.load(at: saved.root)
            let documentsMatch = saved.documents == checked.documents
            #expect(documentsMatch)
            let savedCount = checked.documents.first?.sources.first?.segments.count
            #expect(savedCount == Policy.maxSegments)
            #expect(try LibraryAudit.inspect(at: checked.root).findings.isEmpty)
            let marker = saved.root.appending(path: Policy.manifest)
            let before = try Data(contentsOf: marker)
            try wordWithTextBox(F.paragraph, before: F.outer).write(to: input)
            let extra = Document(title: F.copy, body: F.copy)
            #expect(throws: Problem.self) { _ = try LibraryStore.save(extra, in: checked, importing: [input]) }
            let manifestUnchanged = try Data(contentsOf: marker) == before
            let documentsUnchanged = try LibraryStore.load(at: checked.root).documents == checked.documents
            #expect(manifestUnchanged)
            #expect(documentsUnchanged)
        }
    }

    @Test("整库回退不应增加某个文件的索引字节或段数")
    func wordCompatibilityDoesNotInflateBudgets() throws {
        typealias F = StoredWord
        let duplicated = "<w:p><w:pict><w:txbxContent>\(F.paragraph)</w:txbxContent></w:pict></w:p>"
        let cases = [
            try wordWithTextBox(F.paragraph, before: "甲"),
            try wordWithTextBox("<w:p/>", before: String(F.outer.prefix(Policy.maxName)),
                                following: duplicated + duplicated),
            try wordWithTextBox(F.paragraph, following: F.lost + F.lost)
        ]
        for data in cases {
            let current = try LibraryFormat.segments(data, ext: OfficeFormat.word.rawValue)
            let reparsed = try LibraryFormat.segments(data, ext: OfficeFormat.word.rawValue, origin: .legacyReindex)
            #expect(reparsed == current)
        }
    }

    @Test func extractsSheetRowsAndSharedStringsWithoutRunningFormulas() throws {
        let schema = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        func sheet(_ index: Int) throws -> Data {
            let shared = "<sst xmlns=\"\(schema)\"><si><t>交付</t></si></sst>"
            let values = """
            <worksheet xmlns="\(schema)"><sheetData><row r="8">
              <c t="s"><v>\(index)</v></c><c t="inlineStr"><is><t>日期</t></is></c>
              <c><f>1+1</f><v>2</v></c>
            </row></sheetData></worksheet>
            """
            return try archive("xl/workbook.xml", type: "spreadsheetml.sheet", body: "<workbook xmlns=\"\(schema)\"/>",
                               extra: [("xl/sharedStrings.xml", shared), ("xl/worksheets/sheet2.xml", values)])
        }
        let rows = try LibraryFormat.segments(sheet(0), ext: "xlsx")
        #expect(rows == [.init(locator: "工作表 2 · 第 8 行", text: "交付 · 日期 · 2")])
        #expect(throws: Problem.self) { try LibraryFormat.segments(sheet(1), ext: "xlsx") }
    }

    @Test func slidesAreReadInNumericPartOrder() throws {
        let schema = "http://schemas.openxmlformats.org/presentationml/2006/main"
        func slide(_ text: String) -> String {
            "<sld xmlns=\"\(schema)\"><p><t>\(text)</t></p></sld>"
        }
        let file = try archive("ppt/presentation.xml", type: "presentationml.presentation",
                               body: "<presentation xmlns=\"\(schema)\"/>",
                               extra: [("ppt/slides/slide10.xml", slide("第十")), ("ppt/slides/slide2.xml", slide("第二"))])
        let rows = try LibraryFormat.segments(file, ext: "pptx")
        #expect(rows.map(\.text) == ["第二", "第十"])
        #expect(rows.first?.locator == "幻灯片 2 · 第 1 段")
    }

    @Test func imagesNeedValidContentAndDoNotInventText() throws {
        for (ext, type) in [("png", UTType.png), ("JPG", .jpeg), ("tif", .tiff), ("gif", .gif)] {
            let bytes = try image(type)
            #expect(try LibraryFormat.segments(bytes, ext: ext).isEmpty)
            #expect(throws: Problem.self) { try LibraryFormat.segments(Data("伪装图片".utf8), ext: ext) }
            #expect(throws: Problem.self) { try LibraryFormat.segments(bytes, ext: "docx") }
        }
        let png = try image(.png)
        #expect(throws: Problem.self) { try LibraryFormat.segments(png, ext: "jpeg") }
        #expect(throws: Problem.self) { try LibraryFormat.segments(png.prefix(12), ext: "png") }
        #expect(AttachmentFormat.byteLimit(ext: "png") == Policy.maxBytes)
        #expect(AttachmentFormat.byteLimit(ext: "txt") == Policy.maxRecord)
    }

    @Test func roundTripImageAndWordExportDetachAndReferenceCounting() throws {
        try fixture { folder in
            let imageURL = folder.appending(path: "研发截图.PNG")
            let report = folder.appending(path: "交接.docx")
            try image(.png).write(to: imageURL)
            try word(document).write(to: report)
            let base = try LibraryStore.create(at: folder.appending(path: "资料"), name: "资料")
            let doc = Document(title: "说明", body: "")
            var library = try LibraryStore.save(doc, in: base, importing: [report, imageURL])
            let loaded = try LibraryStore.load(at: library.root)
            #expect(loaded.documents == library.documents)
            let first = try #require(loaded.documents.first)
            #expect(first.matches("验收标准") && first.matches("研发截图"))
            let picture = try #require(first.sources.last)
            let file = try LibraryStore.sourceURL(picture, in: loaded)
            let preview = try LibraryStore.attachmentPreviewBytes(at: file, for: picture)
            #expect(preview == (try Data(contentsOf: imageURL)))
            let copy = try LibraryStore.export(library, to: folder.appending(path: "副本"))
            #expect(try LibraryStore.load(at: copy.root).documents == loaded.documents)
            #expect(throws: Problem.self) { try LibraryStore.exportLegacy(library, to: folder.appending(path: "旧版")) }
            #expect(throws: Problem.self) { try LibraryStore.save(first, in: library, removing: Set(first.sources.map(\.id))) }
            #expect(throws: Problem.self) { try LibraryStore.save(first, in: library, removing: [UUID()]) }
            let second = Document(title: "另一个引用", body: "保留正文")
            library = try LibraryStore.save(second, in: library, importing: [imageURL])
            library = try LibraryStore.save(first, in: library, removing: [picture.id])
            #expect(fm.fileExists(atPath: file.path))
            let sharedDoc = try #require(library.documents.first { $0.id == second.id })
            library = try LibraryStore.save(sharedDoc, in: library, removing: Set(sharedDoc.sources.map(\.id)))
            #expect(!fm.fileExists(atPath: file.path))
            #expect(fm.fileExists(atPath: imageURL.path))
            #expect(try LibraryStore.load(at: library.root).documents == library.documents)
        }
    }
}
