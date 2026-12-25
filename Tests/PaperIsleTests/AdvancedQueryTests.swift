import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct AdvancedQueryTests {
    private func entry(_ doc: Document, folders: [LibraryFolder] = [], mode: AccessMode = .local) -> Entry {
        let library = Library(id: UUID(), name: "产品 Wiki", revision: UUID(),
                              root: URL(fileURLWithPath: "/资料/分享副本"), documents: [doc], folders: folders)
        return Entry(library: library, mode: mode, doc: doc)
    }

    private func hit(_ query: String, _ item: Entry) throws -> SearchHit? {
        try AdvancedQuery(query).evaluator(for: item.library).match(item)
    }

    private func source(_ name: String = "发布.PDF") -> Source {
        Source(name: name, digest: "hash", segments: [
            Segment(locator: "第 4 页", text: "支持上海"),
            Segment(locator: "第 4 页", text: "南京推广计划\n" + String(repeating: "会议记录", count: Desktop.summaryLength) + "关键审批，已通过。")
        ])
    }

    @Test func termsCanSpanFieldsButPhrasesCannotSpanSegments() throws {
        let file = source()
        let item = entry(Document(title: "复盘", body: "monthly internal    review", sources: [file], tags: ["待发布"]))
        let found = try #require(try hit(#"复盘 关键审批 "MONTHLY internal" 待发布 -未通过"#, item))
        #expect(found.term == "MONTHLY internal")
        #expect(found.snippet.contains("monthly internal"))
        #expect(found.sourceID == nil && found.segmentIndex == nil)
        #expect(try hit("“internal review”", item) == nil)
        #expect(try hit("上海 南京", item) != nil)
        #expect(try hit(#""上海南京""#, item) == nil)
        #expect(try hit(#"复盘 -"monthly internal""#, item) == nil)
        #expect(try hit("-关键审批", item) == nil)
        #expect(try hit("复盘 无匹配", item) == nil)
        let original = try #require(try hit("复盘 关键审批", item))
        #expect(original.sourceID == file.id)
        #expect(original.segmentIndex == 1)
        #expect(original.location.contains(file.name) && original.location.contains("第 4 页"))
        #expect(original.term == "关键审批")
        #expect(original.snippet.contains("关键审批，已通过"))
        #expect(original.snippet.count < Policy.maxQuery)
    }

    @Test func ordinaryPunctuationAndEscapedPhrasesRemainLiteral() throws {
        let literal = #"标签 "xyz" \ 工作"#
        let item = entry(Document(title: "-title", body: "http://a.example:99/日志 sync:failed tag:用户 \(literal)"))
        #expect(try hit("http://a.example:99/日志 sync:failed", item) != nil)
        #expect(try hit(#""-title" "tag:用户""#, item) != nil)
        #expect(try hit("tag:用户", item) == nil)
        let value = try #require(try hit(AdvancedQuery.quoted(literal), item))
        #expect(value.term == literal)
        #expect(try AdvancedQuery("   ").isEmpty)
        #expect(try AdvancedQuery("tag:用户 -title").indexTerm == nil)
        #expect(try AdvancedQuery(#"a "b c" -forbidden tag:项目会议"#).indexTerm == "b c")
    }

    @Test func invalidConditionsAreRejectedBeforeSearching() {
        let invalid = [
            "-", "- 词", #"tag:"""#, "folder:", "folder:/", "folder:A/", "folder:A//B", "folder:../B", "folder:./B",
            "tag:#错误", "-author:", "library:", "type:exe", "-type:", "after:2025-02-29", "before:2026-1-01",
            "after:0000-01-01", "before:2026-12-03 after:2026-12-03", "after:2026-12-04 -after:2026-12-03",
            "正文\n音频", "正文\u{0}音频", #""未闭合"#, #"tag:"短语"字"#, "author:“未闭合",
            String(repeating: "a", count: Policy.maxQuery + 1),
            "a" + String(repeating: "\u{301}", count: ReadingPolicy.maxQueryBytes)
        ]
        for raw in invalid {
            #expect(throws: Problem.self, "raw = \(raw)") { _ = try AdvancedQuery(raw) }
        }
    }

    @Test func anchoredRelativeAndNegativePathsHandleDuplicateNames() throws {
        let north = LibraryFolder(name: "华北")
        let group = LibraryFolder(name: "Ops Team", parentID: north.id)
        let archive = LibraryFolder(name: "归档", parentID: group.id)
        let local = LibraryFolder(name: "Ops Team")
        let rows = [group, archive, local, north]
        let nested = entry(Document(title: "记录", body: "", folderID: archive.id), folders: rows)
        let direct = entry(Document(title: "记录", body: "", folderID: local.id), folders: rows)
        let root = entry(Document(title: "记录", body: ""), folders: rows)
        let relative = #"folder:"ops team""#
        #expect(try hit(relative, nested) != nil)
        #expect(try hit(relative, direct) != nil)
        #expect(try hit(relative, root) == nil)
        #expect(try hit(#"folder:"/Ops Team""#, nested) == nil)
        #expect(try hit(#"folder:"/Ops Team""#, direct) != nil)
        #expect(try hit(#"folder:"/华北/Ops Team" folder:归档"#, nested) != nil)
        #expect(try hit(#"folder:"ops team/归档""#, nested) != nil)
        #expect(try hit("folder:华北/归档", nested) == nil)
        #expect(try hit("folder:华北 -folder:归档", nested) == nil)
        #expect(try hit("-folder:华北", root) != nil)
        #expect(try hit("-folder:华北", direct) != nil)
        #expect(try hit("-folder:华北", nested) == nil)
        let evaluator = try AdvancedQuery(relative).evaluator(for: nested.library)
        #expect(evaluator.match(direct) == nil)
    }

    @Test func deepTreeIsResolvedWithoutRecursion() throws {
        var folders = [LibraryFolder(name: "起点")]
        for _ in 0..<2_000 { folders.append(LibraryFolder(name: "下一级", parentID: folders.last?.id)) }
        let item = entry(Document(title: "末尾", body: "", folderID: folders.last?.id), folders: folders.reversed())
        #expect(try hit("folder:/起点", item) != nil)
        #expect(try hit("folder:下一级 -folder:/起点", item) == nil)
    }

    @Test func metadataUsesExactLabelsAndTheMountedName() throws {
        let doc = Document(title: "版本", body: "作者：王三", tags: ["Review Team", "待评审"],
                           attributes: [DocumentField.author.rawValue: "张三", "状态": "已发布"])
        let item = entry(doc, mode: .readOnly)
        let filtered = try #require(try hit(#"TAG:"review TEAM" tag:待评审 author:张三 library:"产品 wiki" -tag:废弃"#, item))
        #expect(filtered.term.isEmpty && filtered.sourceID == nil && filtered.score == 0)
        #expect(try hit("library:分享副本", item) != nil)
        #expect(try hit("library:分享副本", entry(doc)) == nil)
        #expect(try hit("tag:review", item) == nil)
        #expect(try hit("author:王三", item) == nil)
        #expect(try hit("author:张", item) == nil)
        #expect(try hit("library:产品", item) == nil)
        #expect(try hit("author:eva", entry(Document(title: "记录", body: "", attributes: ["Author": "Eva"]))) != nil)
        let attribute = try #require(try hit("已发布", item))
        #expect(attribute.location == "状态" && attribute.snippet == "已发布" && attribute.term.isEmpty)
    }

    @Test func formatFiltersUseExistingLibraryKindsAndExtensions() throws {
        let names = ["文稿.DOCX", "汇报.Pptx", "排期.xlsx", "截图.png", "版本.MARKDOWN", "说明.txt", "报告.pdf"]
        let item = entry(Document(title: "多原件", body: "", sources: names.map(source)))
        for kind in ["pdf", "docx", "XLSX", "pptx", "image", "png", "txt", "md", "markdown", "topic", "untagged", "root"] {
            #expect(try hit("type:\(kind)", item) != nil)
            #expect(try hit("-type:\(kind)", item) == nil)
        }
        #expect(try hit("type:docx type:pdf", item) != nil)
        #expect(try hit("type:jpeg", item) == nil)
        #expect(try hit("type:note", item) == nil)
        let note = entry(Document(title: "版本.pdf", body: "png"))
        #expect(try hit("type:note -type:pdf", note) != nil)
        #expect(try hit("type:image", note) == nil)
    }

    @Test func localCalendarDayHasInclusiveStartAndExclusiveEnd() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))
        let end = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        for query in ["after:2024-02-29 before:2024-03-01", "-before:2024-02-29 -after:2024-03-01"] {
            for (date, expected) in [(start.addingTimeInterval(-1), false), (start, true), (end.addingTimeInterval(-1), true), (end, false)] {
                let item = entry(Document(title: "记录", body: "", modified: date))
                #expect((try hit(query, item) != nil) == expected)
            }
        }
    }

    @Test func rankingUsesStrongestFieldWhileKeepingAReadableTarget() throws {
        let docs = [Document(title: "接口", body: "有接口"),
                    Document(title: "接口设计", body: ""),
                    Document(title: "标签", body: "", tags: ["接口"]),
                    Document(title: "属性", body: "", attributes: ["类型": "接口"]),
                    Document(title: "原件", body: "", sources: [source("接口.txt")]),
                    Document(title: "正文", body: "接口接口")]
        let hits = try docs.map { doc in try #require(try hit("接口", entry(doc))) }
        #expect(zip(hits, hits.dropFirst()).allSatisfy { $0.score > $1.score })
        #expect(hits.first?.term == "接口" && hits.first?.location == "正文")
        #expect(hits.last?.term == "接口")
        #expect(hits.dropFirst().first?.term.isEmpty == true)
        let long = String(repeating: "词", count: Policy.maxQuery)
        let item = entry(Document(title: "记录", body: "前缀" + long + "后缀"))
        #expect(try hit(long, item)?.snippet.contains(long) == true)
    }

    @Test func sqlitePreselectionPreservesActualMatches() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let library = try LibraryStore.create(at: root.appending(path: "样本"), name: "研究")
        let folder = LibraryFolder(name: "研发部")
        let docs = [
            Document(title: "复盘", body: #"sync:done "Ship It""#, sources: [source()], folderID: folder.id, tags: ["成功"]),
            Document(title: "复盘", body: "失败", sources: [source()], folderID: folder.id, tags: ["废弃"]),
            Document(title: "部署", body: "未复核")
        ]
        let shelf = Shelf(library: Library(id: library.id, name: library.name, revision: library.revision,
                                           root: library.root, documents: docs, folders: [folder]), mode: .local)
        let database = LibraryDatabase(url: root.appending(path: "index.sqlite"))
        try await database.sync([shelf])
        for raw in ["folder:研发部 复盘 关键审批 -失败", #"tag:成功 "Ship It" sync:done"#,
                    "复 -tag:废弃", "type:pdf 发布.PDF 复盘", #"复盘 "\"Ship It\"""#] {
            let query = try AdvancedQuery(raw)
            let term = try #require(query.indexTerm)
            let candidates = try await database.matching(term, in: [shelf])
            let evaluator = query.evaluator(for: shelf.library)
            let results = Set(docs.compactMap { doc -> EntryKey? in
                let item = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                return evaluator.match(item) == nil ? nil : item.id
            })
            #expect(!results.isEmpty && results.isSubset(of: candidates))
        }
    }
}
