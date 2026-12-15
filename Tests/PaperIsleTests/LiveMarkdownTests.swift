import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("即时 Markdown 源码范围")
struct LiveMarkdownTests {
    private typealias Plan = LiveMarkdown

    private enum Sample {
        static let unicode = "𠮷👍🏽e\u{301}"
        static let tick = MarkdownFormat.code.rawValue
        static let doubleTick = tick + tick
        static let fence = doubleTick + tick
        static let target = "https://example.invalid/folder_(test)/__raw__"
        static let control = "\u{0}"
        static let invalidSize = Policy.maxNote + 1
        static let oversized = String(repeating: "文", count: Policy.maxNote / 2)
    }

    /// Check the indices against the editor's own boundary rules and
    /// reconstruct the original byte sequence, including all line endings.
    private func checked(_ source: String) throws -> [Plan.Line] {
        let lines = try Plan(source).lines
        let string = source as NSString
        var cursor = Int.zero, restored = ""
        for line in lines {
            try MarkdownPolicy.check(line.range, in: source)
            #expect(line.range.location == cursor)
            restored += string.substring(with: line.range)
            cursor = NSMaxRange(line.range)
            if let prefix = line.prefix {
                try MarkdownPolicy.check(prefix, in: source)
                #expect(prefix.length > .zero && NSIntersectionRange(prefix, line.range) == prefix)
            }
            var previous = line.range.location
            for span in line.spans {
                try MarkdownPolicy.check(span.range, in: source)
                try MarkdownPolicy.check(span.content, in: source)
                #expect(span.range.location >= previous && NSIntersectionRange(line.range, span.range) == span.range)
                #expect(span.range.location < span.content.location && span.content.length > .zero)
                #expect(NSMaxRange(span.content) < NSMaxRange(span.range))
                if let prefix = line.prefix { #expect(NSMaxRange(prefix) <= span.range.location) }
                previous = span.range.location
            }
        }
        #expect(cursor == string.length && restored.utf8.elementsEqual(source.utf8))
        return lines
    }

    @Test("空正文、空行、混合换行和末尾插入点均保留")
    func emptyAndLineEndings() throws {
        let empty = try checked("")
        #expect(empty == [.init(range: NSRange(location: .zero, length: .zero), prefix: nil, block: .body, spans: [])])
        let parts = [Sample.unicode + "\r\n", "\n", "甲\r", "乙\u{2028}", "丙\u{2029}", ""]
        let source = parts.joined(), lines = try checked(source)
        #expect(lines.map { (source as NSString).substring(with: $0.range) } == parts)
        #expect(lines.allSatisfy { $0.block == .body && $0.prefix == nil && $0.spans.isEmpty })
        #expect(try checked("甲\n乙").count == 2)
    }

    @Test("标题、列表、引用和任务仅标记前缀，缩进及编号原样保留")
    func blockPrefixes() throws {
        let parts = [" \t##\t 标题", "\t> >  引用", "  -  列表", "+\t[ ]\t 待办", "* [X] 完成", "- [x]",
                     "  007.   原号", "9)\t续行", "- [y] 无效框", "#无间隔", "####### 太深", "#  ", "正文"]
        let source = parts.joined(separator: "\r\n"), lines = try checked(source)
        let expected: [Plan.Block] = [.heading(2), .quote, .bullet, .task(false), .task(true), .task(true),
                                      .ordered, .ordered, .bullet, .body, .body, .heading(1), .body]
        #expect(lines.map(\.block) == expected)
        let prefixes = lines.compactMap { $0.prefix.map((source as NSString).substring(with:)) }
        #expect(prefixes == ["##\t ", "> >  ", "-  ", "+\t[ ]\t ", "* [X] ", "- [x]", "007.   ", "9)\t", "- ", "#  "])
        #expect(try ChecklistParser.tasks(in: source).map(\.checked) == [false, true])
        #expect(lines.allSatisfy { $0.spans.isEmpty })
    }

    @Test("编号只匹配 ASCII 数字且必须有空白，标题深度和清单规则与阅读器一致")
    func sharedGrammar() throws {
        let maxDigits = String(repeating: "9", count: Plan.maxOrderedDigits)
        let maxHeading = String(repeating: String(ReadingPolicy.headingPrefix), count: ReadingPolicy.maxHeadingDepth)
        let valid = maxDigits + ". 任务"
        #expect(Plan.orderedMarker(in: valid[...]).map(String.init) == maxDigits)
        for line in [maxDigits + "0. 超长", "０. 全角", "3.14", "1)", ". 空号", "-2. 负数", "a. 文字"] {
            #expect(Plan.orderedMarker(in: line[...]) == nil)
            #expect(try checked(line).first?.block == .body)
        }
        let headings = try checked(maxHeading + " 最深\n" + maxHeading + "# 超限")
        #expect(headings.map(\.block) == [.heading(ReadingPolicy.maxHeadingDepth), .body])
        #expect(Plan.quotedContent(in: "> \t> - [ ] 任务") == "- [ ] 任务")
        #expect(Plan.quotedContent(in: ">未留间隔") == nil)
    }

    @Test("正文尚未输入时空标题保留编辑字号，不生成阅读目录项")
    func emptyHeading() throws {
        for depth in 1...ReadingPolicy.maxHeadingDepth {
            let marks = String(repeating: String(ReadingPolicy.headingPrefix), count: depth)
            let title = marks + " \t "
            let source = "\t" + title + "\r\n"
            let row = try #require(try checked(source).first)
            #expect(row.block == .heading(depth) && row.spans.isEmpty)
            #expect(row.prefix == (source as NSString).range(of: title))
            #expect(Paragraph.heading(title) == nil)
            #expect(try checked(marks).first?.block == .body)
        }
        let deep = String(repeating: String(ReadingPolicy.headingPrefix), count: ReadingPolicy.maxHeadingDepth + 1)
        #expect(try checked(deep + " ").first?.block == .body)
    }

    @Test("围栏保留源码，短围栏和语言后缀不能提前闭合，引用不越界")
    func fencedAndQuotedCode() throws {
        let tick = Sample.fence
        let parts = ["  ~~~~md", "- [ ] **示例**", "~~~", "~~~~swift", tick, "~~~~\t", "## 章节",
                     "> " + tick + "swift", "> > " + tick, "> **代码**", "> " + tick,
                     "> " + tick, "> - [x] 示例", "- [ ] 真实", tick, "_未闭合代码_", ""]
        let source = parts.joined(separator: "\n")
        let lines = try checked(source)
        let expected: [Plan.Block] = [.fence, .code, .code, .code, .code, .fence, .heading(2),
                                      .fence, .code, .code, .fence, .fence, .code, .task(false), .fence, .code, .code]
        #expect(lines.map(\.block) == expected)
        #expect(lines.filter { $0.block == .code || $0.block == .fence }
            .allSatisfy { $0.prefix == nil && $0.spans.isEmpty })
    }

    @Test("行内范围以绝对 UTF‑16 记录，嵌套按外层在前，纯代码和链接目标不再解释")
    func nestedAndAbsoluteRanges() throws {
        let code = Sample.doubleTick + "a" + Sample.tick + "**原样**" + Sample.doubleTick
        let label = "说明 **重点**"
        let link = "[" + label + "](" + Sample.target + ")"
        let outer = "**粗体 _斜体_ 与 " + code + "**"
        let source = Sample.unicode + "\r\n\t- [x] " + Sample.unicode + outer + " " + link + " ~~旧~~"
        let lines = try checked(source)
        let row = try #require(lines.last)
        #expect(row.block == .task(true))
        #expect(row.spans.map(\.style) == [.bold, .italic, .code, .link, .bold, .strike])
        let text = source as NSString
        let markers = [outer, "_斜体_", code, link, "**重点**", "~~旧~~"]
        let content = ["粗体 _斜体_ 与 " + code, "斜体", "a" + Sample.tick + "**原样**", label, "重点", "旧"]
        #expect(row.spans.map { text.substring(with: $0.range) } == markers)
        #expect(row.spans.map { text.substring(with: $0.content) } == content)
    }

    @Test("单双星、下划线与三重嵌套保留各自标记边界")
    func emphasis() throws {
        let body = "中*斜体*文 __粗__ ~~_删除_~~ ***两种*** **外 *内*** *外 **内***"
        let spans = try #require(try checked(body).first).spans
        let expected: [Plan.Style] = [.italic, .bold, .strike, .italic, .italic, .bold, .bold, .italic, .italic, .bold]
        #expect(spans.map(\.style) == expected)
        let contents = spans.map { (body as NSString).substring(with: $0.content) }
        #expect(contents == ["斜体", "粗", "_删除_", "删除", "**两种**", "两种", "外 *内*", "内", "外 **内**", "内"])
    }

    @Test("反斜线、链接括号、组合字符和字面内容不会被错误拆开")
    func escapesAndLiterals() throws {
        let inert = [#"\*普通\*"#, #"\**普通**"#, #"\[标题](路径)"#, "snake_case_name", "a__b__c",
                     "** ", "空 ~~ ~~", "****", "无法 **跨\n行**", "[空]()", "[](地址)", "[未闭](地址",
                     "[空 格](错误 目标)", "![图片](https://example.invalid)", "[[普通双链]]",
                     "*\u{301}不可拆*", Sample.tick + "未闭合", ##"\# 标题"##, #"\- [ ] 任务"#]
        for source in inert {
            let rows = try checked(source)
            #expect(rows.allSatisfy { $0.block == .body && $0.prefix == nil && $0.spans.isEmpty })
        }
        let link = #"[说明\]与文字](files/a\(b\).md)"#
        let source = "**" + Sample.unicode + "** " + link
        let spans = try #require(try checked(source).first).spans
        #expect(spans.map(\.style) == [.bold, .link])
        #expect(spans.map { (source as NSString).substring(with: $0.content) } == [Sample.unicode, #"说明\]与文字"#])
    }

    @Test("正文和格式上限、病态未闭合输入与取消")
    func limitsAndCancellation() async throws {
        #expect(throws: Problem.self) { try Plan(Sample.control) }
        #expect(throws: Problem.self) { try Plan(String(repeating: "甲", count: Sample.invalidSize)) }
        let largeCluster = "e" + String(repeating: "\u{301}", count: Policy.maxRecord / 2)
        #expect(throws: Problem.self) { try Plan(largeCluster) }
        let huge = "**" + Sample.oversized + "** **末尾**"
        let last = try #require(try Plan(huge).lines.first)
        #expect(last.spans.map { (huge as NSString).substring(with: $0.content) } == ["末尾"])
        for unit in ["[", "[x](", "_", Sample.tick] {
            let text = String(repeating: unit, count: Policy.maxNote / unit.count)
            #expect(try Plan(text).lines.first?.spans.isEmpty == true)
        }
        let job = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Plan(huge)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }
}
