import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct WikiChangeTests {
    private func library(_ documents: [Document]) -> Library {
        Library(id: UUID(), name: "本地测试", revision: UUID(),
                root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), documents: documents)
    }

    private func fixture(_ run: (Library, URL) throws -> Void) throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: base) }
        try run(LibraryStore.create(at: base.appending(path: "测试"), name: "测试"), base)
    }

    private func manifest(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    @Test func linesAndCountsIgnoreExamplesAndKeepMixedLineEndings() throws {
        #expect(WikiLinks.lines(in: "") == [""])
        #expect(WikiLinks.lines(in: "甲\n乙\r\n丙\r丁\n") == ["甲", "乙", "丙", "丁", ""])
        #expect(WikiLinks.lines(in: "\n\n") == ["", "", ""])
        let body = "𠮷[[甲]]\r\n \t~~~~md\r[[例子]]\n~~~\n[[例子二]]\r\n~~~~~\n"
            + "`[[内联]]` [[ 甲 ]] [[乙]]\u{2028}```swift\n[[示例]]\n```\r\n[[丙]]"
        #expect(try WikiLinks.counts(in: body) == ["甲": 2, "乙": 1, "丙": 1])
        #expect(try WikiLinks.counts(in: "[[甲]]\n~~~\n[[未闭合]]") == ["甲": 1])
        #expect(throws: Problem.self) { try WikiLinks.counts(in: "非法\u{0}字符") }
        #expect(throws: Problem.self) { try WikiLinks.counts(in: String(repeating: "a", count: Policy.maxNote + 1)) }
        let unbound = (0...Policy.maxReferences).map { "[[\($0)]]" }.joined()
        #expect(try WikiLinks.counts(in: unbound).count == Policy.maxReferences + 1)
    }

    private enum InlineExample {
        static let sample = "示例", actual = "真实", title = "说明"
        static let link = "[[真实]]"
        static let text = "𠮷前 ``[[示例]] ` 内容`` [[真实]] `[[示例]]`"
        static let unmatched = "``[[真实]] `[[示例]]`"
        static let separateLines = "`[[真实]]\r\n[[真实]]`"
        static let library = "原生库", renamed = "资料汇编", removed = "已删除"
        static let oldText = "𠮷前 ``[[  示例  ]] ` 内容`` " + link
    }

    @Test("行内代码只由同宽反引号闭合，保留代码外的链接及其 UTF-16 位置")
    func mixedBackticks() throws {
        typealias F = InlineExample
        let spans = WikiLinks.spans(in: F.text)
        #expect(spans.map(\.label) == [F.actual])
        #expect(spans.first?.range == (F.text as NSString).range(of: F.link))
        #expect(try WikiLinks.counts(in: F.text) == [F.actual: spans.count])
        #expect(WikiLinks.spans(in: F.unmatched).map(\.label) == [F.actual])
        #expect(WikiLinks.spans(in: F.separateLines).map(\.label) == [F.actual, F.actual])
        let example = Document(title: F.sample, body: F.sample)
        let actual = Document(title: F.actual, body: F.actual)
        var document = Document(title: F.title, body: F.text)
        let candidates = [actual, example]
        let links = try WikiLinks.bindings(for: document, prior: nil, in: candidates)
        #expect(links == [actual.title: actual.id])
        document.references = [example.title: example.id]
        let retained = try WikiLinks.bindings(for: document, prior: document, in: candidates)
        #expect(retained[example.title] == example.id && retained[actual.title] == actual.id)
    }

    @Test("原生库只改元数据保留代码中的旧绑定，不恢复已删除的标签，也不覆盖新绑定")
    func nativeMetadataPreservesHiddenBindings() throws {
        typealias F = InlineExample
        try fixture { _, work in
            let root = work.appending(path: F.library)
            var current = try LibraryStore.createMarkdown(at: root, name: F.library)
            let example = Document(title: F.sample, body: F.sample)
            let actual = Document(title: F.actual, body: F.actual)
            let note = Document(title: F.title, body: F.oldText)
            for item in [example, actual, note] { current = try LibraryStore.save(item, in: current) }
            let sidecar = root.appending(path: MarkdownPolicy.record(note.id))
            func stored() throws -> [String: UUID] {
                let record = try JSONDecoder().decode(MarkdownPolicy.Record.self, from: Data(contentsOf: sidecar))
                return record.references ?? [:]
            }
            // The original target differs from today's title match.
            let prior = MarkdownPolicy.Record(references: [F.sample: actual.id, F.actual: actual.id, F.removed: example.id])
            try MarkdownPolicy.encoded(prior).write(to: sidecar, options: .atomic)
            let opened = try LibraryStore.load(at: root)
            #expect(opened.documents.first { $0.id == note.id }?.references == [F.actual: actual.id])
            let renamed = try LibraryStore.organize(.renameLibrary(F.renamed), in: opened)
            #expect(try stored() == [F.sample: actual.id, F.actual: actual.id])
            let change = WikiLinks.Change.bind(label: F.actual, targetID: example.id)
            let plan = try WikiLinks.preview(change, sourceID: note.id, in: renamed)
            let rebound = try LibraryStore.save(plan.document, in: renamed, links: .manual(change))
            #expect(try stored() == [F.sample: actual.id, F.actual: example.id])
            var edited = try #require(rebound.documents.first { $0.id == note.id })
            edited.body = F.link
            _ = try LibraryStore.save(edited, in: rebound)
            #expect(try stored() == [F.actual: example.id])
            let final = try LibraryStore.load(at: root)
            #expect(final.documents.first { $0.id == note.id }?.references == [F.actual: example.id])
        }
    }

    @Test func sameNameBindingsRetainOriginalBytesTimeFilesAndOtherReferences() throws {
        try fixture { start, base in
            let file = base.appending(path: "原件.txt")
            try Data("文档原件".utf8).write(to: file)
            let left = Document(title: "复核", body: "版本甲")
            let right = Document(title: "复核", body: "版本乙")
            let pinned = Document(title: "甲", body: "内容")
            let source = Document(title: "交接", body: "[[复核]]\r\n[[复核]]\r\n`[[复核]]` [[甲]] [[之后]]",
                                  tags: ["产品"], attributes: ["状态": "归档"])
            var data = start
            for note in [left, right, pinned] { data = try LibraryStore.save(note, in: data) }
            data = try LibraryStore.save(source, in: data, importing: [file])
            data = try LibraryStore.save(Document(title: "之后", body: "后来新增"), in: data)
            let original = try #require(data.documents.first { $0.id == source.id })
            #expect(original.references == [pinned.title: pinned.id])
            let before = try LibraryFormat.Manifest.validated(manifest(data))
            let change = WikiLinks.Change.bind(label: left.title, targetID: right.id)
            let plan = try WikiLinks.preview(change, sourceID: source.id, in: data)
            #expect(plan.occurrences == 2 && plan.priorID == nil && !plan.appended)
            let saved = try LibraryStore.save(plan.document, in: data, links: .manual(change))
            #expect(saved.revision != data.revision)
            let reopened = try LibraryStore.load(at: data.root)
            let final = try #require(reopened.documents.first { $0.id == source.id })
            let after = try LibraryFormat.Manifest.validated(manifest(reopened))
            #expect(before.documents.map(\.version) == after.documents.map(\.version))
            #expect(final.sources == original.sources)
            #expect(final.body.utf8.elementsEqual(original.body.utf8))
            #expect(final.modified == original.modified)
            #expect(final.tags == original.tags && final.attributes == original.attributes)
            #expect(final.references == [left.title: right.id, pinned.title: pinned.id])
            let next = WikiLinks.Change.bind(label: left.title, targetID: left.id)
            let second = try WikiLinks.preview(next, sourceID: source.id, in: reopened)
            #expect(second.priorID == right.id)
            let rebound = try LibraryStore.save(second.document, in: reopened, links: .manual(next))
            var revised = second.document
            revised.body += "\r\n新一段"
            let again = try LibraryStore.save(revised, in: rebound)
            #expect(again.documents.first(where: { $0.id == revised.id })?.references[left.title] == left.id)
        }
    }

    @Test func orphanLinkAddsOneParagraphAndPreservesUnrelatedLabels() throws {
        let target = Document(title: "新资料", body: "附录")
        let command = WikiLinks.Change.add(label: "资料索引", targetID: target.id)
        for (text, expected) in [("甲", "甲\n\n"), ("甲\n", "甲\n\n"), ("甲\r", "甲\r\r"),
                                 ("甲\r\n乙", "甲\r\n乙\r\n\r\n"), ("甲\r\n\r\n", "甲\r\n\r\n"),
                                 ("甲\n\n\n", "甲\n\n\n"), ("甲\n乙\r\n", "甲\n乙\r\n\r\n")] {
            let source = Document(title: "来源", body: text)
            let plan = try WikiLinks.preview(command, sourceID: source.id, in: library([target, source]))
            #expect(plan.appended && plan.occurrences == 1 && plan.priorID == nil)
            #expect(plan.document.body.utf8.elementsEqual((expected + "[[资料索引]]").utf8))
            #expect(plan.document.references == ["资料索引": target.id])
        }
        try fixture { start, base in
            let original = base.appending(path: "原文.txt")
            try Data("原件".utf8).write(to: original)
            let source = Document(title: "纯附件", body: "")
            let data = try LibraryStore.save(source, in: LibraryStore.save(target, in: start), importing: [original])
            let addition = try WikiLinks.preview(command, sourceID: source.id, in: data)
            #expect(addition.document.body == "[[资料索引]]")
            _ = try LibraryStore.save(addition.document, in: data, links: .manual(command))
            let disk = try LibraryStore.load(at: data.root)
            let final = try #require(disk.documents.first { $0.id == source.id })
            #expect(final.body == addition.document.body && final.references == addition.document.references)
            #expect(final.sources == addition.document.sources)
        }
    }

    @Test func rejectsMissingTargetsDuplicatesCyclesAndCode() throws {
        let source = Document(title: "来源", body: "[[计划]]")
        let target = Document(title: "计划", body: "目标")
        let bind = WikiLinks.Change.bind(label: target.title, targetID: target.id)
        let add = WikiLinks.Change.add(label: target.title, targetID: target.id)
        func reject(_ change: WikiLinks.Change, documents: [Document]) {
            let data = library(documents)
            #expect(throws: Problem.self) { try WikiLinks.preview(change, sourceID: source.id, in: data) }
        }
        reject(.bind(label: target.title, targetID: source.id), documents: [source, target])
        reject(bind, documents: [target])
        reject(bind, documents: [source])
        reject(bind, documents: [source, target, target])
        reject(add, documents: [source, target])
        var bound = source
        bound.references[target.title] = target.id
        reject(bind, documents: [bound, target])
        bound.references[target.title] = UUID()
        let repair = try WikiLinks.preview(bind, sourceID: source.id, in: library([target, bound]))
        #expect(repair.priorID == bound.references[target.title])
        #expect(repair.document.references[target.title] == target.id)
        var back = target
        back.references = [source.title: source.id]
        reject(bind, documents: [source, back])
        var code = source
        code.body = "~~~md\n[[计划]]"
        reject(add, documents: [code, target])
        reject(bind, documents: [code, target])
        code.body += "\n~~~"
        reject(bind, documents: [code, target])
        #expect(try WikiLinks.preview(add, sourceID: source.id, in: library([code, target])).occurrences == 1)
        for name in ["", " ", " [", "标]题", "含\n换行", "含\u{2028}换行", "含\u{0}控制", "首尾 ", String(repeating: "甲", count: Policy.maxName + 1)] {
            reject(.add(label: name, targetID: target.id), documents: [source, target])
        }
    }

    @Test func traversalIsIterativeAndIgnoresIrrelevantPreexistingCycles() throws {
        let source = Document(title: "来源", body: "[[关联]]")
        var chain = [Document]()
        var destination = source.id
        for row in 1..<Policy.maxTopics {
            let node = Document(title: "结点 \(row)", body: "[[后继]]", references: ["后继": destination])
            chain.append(node)
            destination = node.id
        }
        let change = WikiLinks.Change.bind(label: "关联", targetID: destination)
        let cyclic = library(chain + [source])
        #expect(throws: Problem.self) { try WikiLinks.preview(change, sourceID: source.id, in: cyclic) }
        chain[0].references["后继"] = destination
        let existing = library(chain + [source])
        #expect(try WikiLinks.preview(change, sourceID: source.id, in: existing).document.references["关联"] == destination)
    }

    @Test func referenceLimitOnlyRestrictsNetAddsAndBodyLimitRefusesExpansion() throws {
        let target = Document(title: "附录", body: "附录")
        var source = Document(title: "来源", body: "[[0]] [[新]]")
        for i in 0..<Policy.maxReferences { source.references[String(i)] = UUID() }
        let data = library([source, target])
        let bind = WikiLinks.Change.bind(label: "0", targetID: target.id)
        #expect(try WikiLinks.preview(bind, sourceID: source.id, in: data).document.references.count == Policy.maxReferences)
        let new = WikiLinks.Change.bind(label: "新", targetID: target.id)
        #expect(throws: Problem.self) { try WikiLinks.preview(new, sourceID: source.id, in: data) }
        let addition = WikiLinks.Change.add(label: "附录", targetID: target.id)
        #expect(throws: Problem.self) { try WikiLinks.preview(addition, sourceID: source.id, in: data) }
        source.body = String(repeating: "x", count: Policy.maxNote)
        source.references = [:]
        let full = library([source, target])
        #expect(throws: Problem.self) { try WikiLinks.preview(addition, sourceID: source.id, in: full) }
    }

    @Test func manualSaveRejectsStaleSnapshotAndUnrelatedEditsWithoutWriting() throws {
        try fixture { start, base in
            let file = base.appending(path: "附件.txt")
            try Data("示例".utf8).write(to: file)
            let source = Document(title: "来源", body: "[[说明]] e\u{301}")
            let target = Document(title: "附录", body: "附录")
            let data = try LibraryStore.save(source, in: LibraryStore.save(target, in: start), importing: [file])
            let change = WikiLinks.Change.bind(label: "说明", targetID: target.id)
            let plan = try WikiLinks.preview(change, sourceID: source.id, in: data)
            let before = try manifest(data)
            let edits: [(inout Document) -> Void] = [
                { $0.title += " " }, { $0.body += "附加内容" }, { $0.body = $0.body.precomposedStringWithCanonicalMapping },
                { $0.tags = ["新标签"] }, { $0.folderID = UUID() }, { $0.position = 1 }, { $0.modified = .distantPast },
                { $0.references["虚构"] = UUID() }, { $0.sources.removeAll() }, { $0.attributes["状态"] = "更新" }
            ]
            for edit in edits {
                var forged = plan.document
                edit(&forged)
                #expect(throws: Problem.self) { try LibraryStore.save(forged, in: data, links: .manual(change)) }
            }
            let stray = Document(title: "新文档", body: "说明")
            #expect(throws: Problem.self) { try LibraryStore.save(stray, in: data, links: .manual(change)) }
            #expect(throws: Problem.self) { try LibraryStore.save(plan.document, in: data, importing: [file], links: .manual(change)) }
            let id = try #require(plan.document.sources.first?.id)
            #expect(throws: Problem.self) { try LibraryStore.save(plan.document, in: data, removing: [id], links: .manual(change)) }
            #expect(try manifest(data) == before)
            let external = try LibraryStore.save(stray, in: data)
            let updated = try manifest(external)
            #expect(throws: Problem.self) { try LibraryStore.save(plan.document, in: data, links: .manual(change)) }
            #expect(try manifest(data) == updated)
        }
    }

    @Test func olderFenceBindingsAreProtectedByMetadataOnlySaves() throws {
        let target = Document(title: "历史名称", body: "旧文章")
        let prior = Document(title: "说明", body: "  ~~~~\n[[旧链接]]\n  ~~~~", references: ["旧链接": target.id])
        var updated = prior
        updated.tags = ["编辑"]
        #expect(try WikiLinks.bindings(for: updated, prior: prior, in: [target, prior]) == prior.references)
        updated.body = "删除代码"
        #expect(try WikiLinks.bindings(for: updated, prior: prior, in: [target, prior]).isEmpty)
    }
}
