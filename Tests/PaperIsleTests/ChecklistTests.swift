import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ChecklistTests {
    @Test func parsesBulletVariantsHeadingsAndMixedLineEndings() throws {
        let body = "- [ ] 准备\r\n# 发布前\r  *\t[X]\t压测 \n\t+   [x] 更新 **文档**\n## 发布后\n- [ ] [[回访]]"
        let tasks = try ChecklistParser.tasks(in: body)
        #expect(tasks.map(\.lineNumber) == [1, 3, 4, 6])
        #expect(tasks.map(\.checked) == [false, true, true, false])
        #expect(tasks.map(\.heading) == [nil, "发布前", "发布前", "发布后"])
        #expect(tasks.map(\.text) == ["准备", "压测", "更新 **文档**", "[[回访]]"])
        #expect(tasks.map { (body as NSString).substring(with: $0.markerRange) } == [" ", "X", "x", " "])
    }

    @Test func fencesIgnoreCodeHeadingsAndInnerOrShorterDelimiters() throws {
        let body = """
        # 摘要
          ~~~~swift
        # 被忽略
        - [ ] 代码示例
        ~~~
        - [ ] 太短
        ~~~~script
        - [ ] 结尾非空
          ~~~~~
        ```inline```
        - [ ] 第一项
        ```md
        - [x] 示例
        ~~~
        + [x] 示例
        ```
        * [ ] 第二项
        ```
        - [ ] 代码未结束
        """
        let items = try ChecklistParser.tasks(in: body)
        #expect(items.map(\.text) == ["第一项", "第二项"])
        #expect(items.allSatisfy { $0.heading == "摘要" })
        #expect(!ChecklistParser.isSingleToggle(from: body, to: body.replacingOccurrences(of: "[ ] 代码示例", with: "[x] 代码示例")))
    }

    @Test func incompleteBoxesProseQuotesAndEmptyBodiesAreIgnored() throws {
        let prose = ["", "- [ ] ", "- [ ]", "- [x]  \t ", "- [v] 非法", "- [X]无分隔", "- [] 省略", "*[ ] 粘连",
                     "+ [x", "- [\t] 标记非空格", "1. [ ] 内容", "[ ] 内容", "文字 - [ ] 文字", "> - [x] 引用"]
        for body in prose { #expect(try ChecklistParser.tasks(in: body).isEmpty) }
        #expect(throws: Problem.self) { try ChecklistParser.tasks(in: "- [ ] 异常\0") }
        #expect(throws: Problem.self) { try ChecklistParser.tasks(in: String(repeating: "a", count: Policy.maxNote + 1)) }
    }

    @Test func oneTogglePreservesUTF8CRLFIndentationAndDuplicateLabels() throws {
        let header = "# 团队 𠮷 e\u{301}\r\n"
        let line = "\t*  [ ]\t准备  \r\n"
        let input = header + line + line
        let output = header + line + "\t*  [x]\t准备  \r\n"
        let item = try #require(ChecklistParser.tasks(in: input).last)
        let next = try item.toggled(in: input)
        #expect(next.utf8.elementsEqual(output.utf8))
        #expect(ChecklistParser.isSingleToggle(from: input, to: next))
        let checked = try #require(ChecklistParser.tasks(in: next).last)
        #expect(try checked.toggled(in: next).utf8.elementsEqual(input.utf8))
        #expect(ChecklistParser.isSingleToggle(from: "- [X] A", to: "- [ ] A"))
    }

    @Test func staleOrCompoundWritesAreRejectedEvenForEquivalentUnicode() throws {
        let input = "- [ ] ABC\n- [X] DEF\n# e\u{301}"
        let row = try #require(ChecklistParser.tasks(in: input).first)
        for stale in [input.precomposedStringWithCanonicalMapping, input + "\n", input + " ", "", "\n" + input] {
            #expect(throws: Problem.self) { try row.toggled(in: stale) }
        }
        for bad in [input, "", "- [x] ABC\n- [ ] DEF\n# e\u{301}", "- [x] BCD\n- [X] DEF\n# e\u{301}",
                    "- [*] ABC\n- [X] DEF\n# e\u{301}", "- [x] ABC\n- [X] DEF\n# é"] {
            #expect(!ChecklistParser.isSingleToggle(from: input, to: bad))
        }
        #expect(!ChecklistParser.isSingleToggle(from: "备注 [ ]", to: "备注 [x]"))
        #expect(!ChecklistParser.isSingleToggle(from: "- [x] A", to: "- [X] A"))
    }
}

struct ChecklistIndexTests {
    private func shelf(_ name: String, _ docs: [Document], mode: AccessMode = .local, id: UUID = UUID()) -> Shelf {
        let library = Library(id: id, name: name, revision: UUID(), root: URL(fileURLWithPath: "/\(name)"), documents: docs)
        return Shelf(library: library, mode: mode)
    }

    @Test func perDocumentAndLibraryScopeUseCompositeIDsAcrossCopies() async throws {
        let one = Document(title: "项目", body: "- [ ] 准备\n- [x] 评审")
        let two = Document(title: "项目", body: "- [ ] 补充")
        let first = shelf("个人", [one, two])
        let second = shelf("副本", [one], mode: .readOnly)
        let shelves = [first, second]
        let index = ChecklistIndex()
        let global = try await index.results(in: shelves, filter: .init())
        #expect(global.total == 5)
        #expect(global.completed == 2)
        #expect(Set(global.rows.map(\.id)).count == global.total)
        let selected = ChecklistFilter(scope: .library(first.id), status: .pending)
        let page = try await index.results(in: shelves, filter: selected)
        #expect(page.rows.map(\.item.text) == ["准备", "补充"])
        #expect(page.total == 3 && page.completed == 1 && page.pending == 2 && page.matched == 2)
        let key = EntryKey(library: second.id, document: one.id)
        let current = try await index.results(in: shelves, filter: .init(scope: .document(key), status: .done))
        #expect(current.total == 2 && current.rows.count == 1)
        let row = try #require(current.rows.first)
        #expect(row.entry.id == key)
        #expect(throws: Problem.self) { try row.toggled(in: second) }
        #expect(throws: Problem.self) { try row.toggled(in: first) }
    }

    @Test func searchIncludesHeadingsTagsTitleAndLibraryButExcludesAttachments() async throws {
        let attachment = Source(id: UUID(), name: "扫描件", digest: "", segments: [.init(locator: "", text: "- [ ] 附件任务")])
        let doc = Document(title: "开发", body: "# 预算\n- [ ] 核对\n## 排期\n+ [x] 沟通", sources: [attachment], tags: ["API"])
        let index = ChecklistIndex()
        let value = shelf("资料", [doc])
        for (query, count) in [("预算", 1), ("沟通", 1), ("api ", 2), ("资料", 2), ("开发", 2), ("附件任务", 0)] {
            let page = try await index.results(in: [value], filter: .init(query: query))
            #expect(page.total == count)
        }
    }

    @Test func staleVersionsAndMissingScopesAreRejectedAndCacheRefreshes() async throws {
        let original = Document(title: "计划", body: "- [ ] 完成", tags: ["同步"], attributes: ["状态": "草稿"])
        let initial = shelf("知识库", [original])
        let index = ChecklistIndex()
        let page = try await index.results(in: [initial], filter: .init())
        let row = try #require(page.rows.first)
        var expected = original
        expected.body = "- [x] 完成"
        #expect(try row.toggled(in: initial) == expected)
        let next = shelf("知识库", [expected], id: initial.id)
        #expect(throws: Problem.self) { try row.toggled(in: nil) }
        #expect(throws: Problem.self) { try row.toggled(in: next) }
        #expect(throws: Problem.self) { try row.toggled(in: Shelf(library: initial.library, mode: .readOnly)) }
        let refreshed = try await index.results(in: [next], filter: .init())
        #expect(refreshed.pending == 0 && refreshed.completed == 1)
        await #expect(throws: Problem.self) { try await index.results(in: [], filter: .init(scope: .document(row.entry.id))) }
        await #expect(throws: Problem.self) { try await index.results(in: [], filter: .init(scope: .library(initial.id))) }
        let empty = try await index.results(in: [shelf("空库", [], id: initial.id)], filter: .init(scope: .library(initial.id)))
        #expect(empty.total == 0)
    }

    @Test func paginationCountsAllMatchesAndValidatesInputs() async throws {
        let count = Policy.textPageSize + 1
        let doc = Document(title: "计划", body: String(repeating: "- [ ] 校对\n", count: count))
        let library = shelf("测试", [doc])
        let index = ChecklistIndex()
        let first = try await index.results(in: [library], filter: .init())
        #expect(first.total == count && first.rows.count == Policy.textPageSize && first.lastPage == 1)
        let last = try await index.results(in: [library], filter: .init(page: first.lastPage))
        #expect(last.rows.count == 1)
        #expect(last.rows.first?.item.lineNumber == count)
        for query in ["\n", "\0", String(repeating: "a", count: Policy.maxQuery + 1)] {
            await #expect(throws: Problem.self) { try await index.results(in: [library], filter: .init(query: query)) }
        }
        for page in [-1, Int.max] {
            await #expect(throws: Problem.self) { try await index.results(in: [library], filter: .init(page: page)) }
        }
    }
}

struct ChecklistNavigationTests {
    private func example(_ body: String) -> Entry {
        let source = Source(name: "示例.md", digest: "test", segments: [.init(locator: "行", text: "- [ ] 同名")])
        let document = Document(title: "同名", body: body, sources: [source])
        let library = Library(id: UUID(), name: "定位", revision: UUID(), root: Desktop.myLibrary, documents: [document])
        return Entry(library: library, mode: .readOnly, doc: document)
    }

    @Test func sameLabelInHeadingExampleAndRepeatedTasksResolvesByRenderedLine() throws {
        for ending in ["\n", "\r\n"] {
            let lines = ["# 同名", "~~~swift", "- [ ] 同名", "~~~", "", "## 𠮷 计划",
                         "- [ ] **同名**", "- [ ] **同名**", "  + [X] 检查 [[计划]]"]
            let entry = example(lines.joined(separator: ending))
            let page = ReadingPage(entry: entry, sourceID: nil)
            let tasks = try ChecklistParser.tasks(in: entry.doc.body)
            let targets = tasks.map { ClippingTarget(checklist: ChecklistRow(entry: entry, item: $0)) }
            #expect(targets.count == 3)
            let labels = targets.map { (page.text as NSString).substring(with: $0.range).clean }
            #expect(labels == ["• [ ] 同名", "• [ ] 同名", "+ [X] 检查 [[计划]]"])
            #expect(targets.map(\.range.location) == targets.map(\.range.location).sorted())
            #expect(Set(targets.map(\.range.location)).count == targets.count)
        }
    }

    @Test @MainActor func revealSwitchesFromAttachmentAndHighlightsTaskWithoutSaving() throws {
        let entry = example("# 摘要\n\n- [ ] **核对**\n- [x] 核对")
        let task = try #require(ChecklistParser.tasks(in: entry.doc.body).last)
        let history = ReadingHistory(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let session = ReadingSession(entry: entry, history: history)
        session.open(entry.doc.sources.first?.id)
        #expect(session.page.sourceID != nil)
        let target = ClippingTarget(checklist: ChecklistRow(entry: entry, item: task))
        session.reveal(target)
        #expect(session.page.sourceID == nil)
        #expect(session.clippingRange == target.range)
        #expect(session.jump.offset == target.range.location)
        #expect((session.page.text as NSString).substring(with: target.range) == "• [x] 核对")
        #expect(session.entry.doc == entry.doc)
    }

    @Test func staleSourceFallsBackToBodyWithoutGuessing() throws {
        let item = try #require(ChecklistParser.tasks(in: "- [ ] 原文").first)
        let entry = example("# 新文\n- [ ] 原文")
        let target = ClippingTarget(checklist: ChecklistRow(entry: entry, item: item))
        #expect(target.sourceID == nil)
        #expect(target.range == NSRange(location: 0, length: 0))
    }
}
