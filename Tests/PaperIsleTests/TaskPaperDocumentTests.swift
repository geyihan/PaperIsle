import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("TaskPaper 与 Markdown 只读转换")
struct TaskPaperDocumentTests {
    private typealias Document = TaskPaperDocument

    private func roundTrip(_ input: String, from source: Document.Format,
                           through other: Document.Format) throws -> Document {
        let first = try Document(input, format: source)
        let converted = try Document(first.render(other), format: other)
        let restored = try Document(converted.render(source), format: source)
        for result in [converted, restored] {
            try #require(result.rows.count == first.rows.count)
            for (original, row) in zip(first.rows, result.rows) {
                #expect(row.title == original.title)
                #expect(row.depth == original.depth)
                #expect(row.heading == original.heading)
                #expect(row.done == original.done)
                #expect(row.fields.tags == original.fields.tags)
                #expect(row.fields.minutes == original.fields.minutes)
                #expect(row.fields.due == original.fields.due)
                #expect(row.fields.planned == original.fields.planned)
                #expect(row.fields.deferred == original.fields.deferred)
                #expect(row.fields.flagged == original.fields.flagged)
            }
        }
        return first
    }

    @Test func taskPaperProjectsAndCompletedTasksRetainAllRecognizedAttributes() throws {
        let input = """
        交付: @tags(甲, 乙)
        \t- 准备 @planned(2028-02-28) @defer(2028-02-27) @due(2028-02-29) @estimate(30m) @flagged
        \t\t- 复核 @done
        \t- 签收 @estimate(2h)
        """
        let tree = try roundTrip(input, from: .taskPaper, through: .markdown)
        #expect(tree.rows.map(\.title) == ["交付", "准备", "复核", "签收"])
        #expect(tree.rows.map(\.heading) == [true, false, false, false])
        #expect(tree.rows.map(\.depth) == [0, 1, 2, 1])
        #expect(tree.rows.map(\.done) == [false, false, true, false])
        try #require(tree.rows.count == 4)
        #expect(tree.rows[0].fields.tags == ["甲", "乙"])
        let fields = tree.rows[1].fields
        #expect(fields.flagged && fields.minutes == 30)
        #expect(fields.planned == "2028-02-28" && fields.deferred == "2028-02-27")
        #expect(fields.due == "2028-02-29" && tree.rows[3].fields.minutes == 120)
        let output = try tree.render(.markdown)
        #expect(output.contains("- [x] 复核"))
    }

    @Test func markdownKeepsNamedSiblingsDoneBranchesAndUnicodeWithCRLF() throws {
        let input = ["# 𠮷野 & café", "## 演示", "- [x] 同名", "  - [ ] A+B / C：一",
                     "- [ ] 同名", "# 下一组", "- 寄给 a@example.invalid"].joined(separator: "\r\n")
        let tree = try roundTrip(input, from: .markdown, through: .taskPaper)
        #expect(tree.rows.map(\.title) == ["𠮷野 & café", "演示", "同名", "A+B / C：一", "同名", "下一组",
                                          "寄给 a@example.invalid"])
        #expect(tree.rows.map(\.depth) == [0, 1, 2, 3, 2, 0, 1])
        #expect(tree.rows.map(\.done) == [false, false, true, false, false, false, false])
        #expect(tree.rows.last?.position == (input as NSString).range(of: "- 寄给").location)
        #expect(tree.rows.last?.line == 7)
        let output = try tree.render(.taskPaper)
        #expect(output.contains("\t\t- 同名 @done") && output.contains("\t\t\t- A+B / C：一"))
    }

    @Test func projectDelimiterAndLineOffsetsFollowTheOriginalUnicodeSource() throws {
        let suffix = "@owner(甲 @done 说明)  @done(2028-02-29T15:00)"
        let input = "-1 交付:\u{3000}@tags(甲)\u{2028}\t- 𠮷野 " + suffix +
            "\r\n\t- 跟进\u{2029}第二组:\t@flagged\r\t- 收尾"
        let tree = try roundTrip(input, from: .taskPaper, through: .markdown)
        let titles = ["-1 交付", "𠮷野", "跟进", "第二组", "收尾"]
        #expect(tree.rows.map(\.title) == titles)
        #expect(tree.rows.map(\.depth) == [0, 1, 1, 0, 1])
        #expect(tree.rows.map(\.line) == Array(1...titles.count))
        for (row, marker) in zip(tree.rows, ["-1 交付:", "\t- 𠮷野", "\t- 跟进", "第二组:", "\t- 收尾"]) {
            #expect(row.position == (input as NSString).range(of: marker).location)
        }
        let markdown = try tree.render(.markdown)
        #expect(markdown.contains(suffix))
        #expect(try Document(markdown, format: .markdown).render(.taskPaper).contains(suffix))
    }

    @Test func invalidRowAfterParagraphSeparatorReportsTheRealLine() {
        do {
            _ = try Document("- 一\u{2028}- 二\u{2029}- 三 @due(2028-02-30)", format: .taskPaper)
            Issue.record("无效日期不得生成部分结果")
        } catch {
            #expect(error.localizedDescription.contains("第 3 行"))
        }
    }

    @Test func quotedAndFencedExamplesNeverBecomeTasksOrMetadata() throws {
        let input = """
        普通说明
        > - [ ] 引用 @due(错误日期)
        ~~~markdown
        # 示例项目
        - [x] 示例任务 @estimate(0m)
        ~~~
        - [ ] 执行
        """
        let tree = try Document(input, format: .markdown)
        #expect(tree.rows.map(\.title) == ["执行"])
        #expect(tree.warnings.contains { $0.contains("第 1 行") })
        let converted = try tree.render(.taskPaper)
        for skipped in ["引用", "示例任务", "示例项目", "普通说明", "@estimate", "@due"] {
            #expect(!converted.contains(skipped))
        }
    }

    @Test func unsupportedAttributeIsPreservedAcrossBothConversions() throws {
        let literal = "@repeat(FREQ=WEEKLY)"
        let input = "- 行动 @estimate(30m) " + literal
        let first = try Document(input, format: .taskPaper)
        let markdown = try first.render(.markdown)
        let second = try Document(markdown, format: .markdown)
        let taskPaper = try second.render(.taskPaper)
        let third = try Document(taskPaper, format: .taskPaper)
        for tree in [first, second, third] {
            try #require(tree.rows.count == 1)
            #expect(tree.rows.first?.title == "行动")
            #expect(tree.rows.first?.fields.minutes == 30)
            #expect(tree.rows.first?.fields.suffix.contains(literal) == true)
            #expect(!tree.warnings.isEmpty)
        }
        #expect(markdown.contains(literal) && taskPaper.contains(literal))
    }

    @Test func invalidFieldsRejectTheWholeDocumentAndIdentifyTheSourceLine() {
        let tooLong = PlanCapacitySettings.estimatedRange.upperBound + 1
        for field in ["@due(2027-02-29)", "@planned(2028-13-01)", "@defer(2028-02-30)",
                      "@tags()", "@estimate(0m)", "@estimate(\(tooLong)m)", "@estimate(30m",
                      "@due(2028-01-01) @due(2028-01-02)"] {
            do {
                _ = try Document("- 有效\n- 无效 " + field, format: .taskPaper)
                Issue.record("不得静默接受无效属性 \(field)")
            } catch {
                #expect(error.localizedDescription.contains("第 2 行"))
            }
        }
    }

    @Test func contradictoryCompletionCannotSilentlyRecheckTask() throws {
        let fromHost = try Document("- A @done(2026-12-28) @tags(甲)", format: .taskPaper)
        let text = try fromHost.render(.markdown)
        #expect(text.contains("@done(2026-12-28)"))
        let edited = text.replacingOccurrences(of: "[x]", with: "[ ]")
        #expect(throws: (any Error).self) { try Document(edited, format: .markdown) }
    }

    @Test func orphanedOrSkippedLevelsAndControlCharactersCannotProducePartialTrees() {
        for input in ["\t- 缺父项", "- 根\n\t\t- 跳级", "- 根\n\t \t- 混合缩进", "- 根\n- 失效\u{0}正文",
                      "- 任务\n\t任务下的项目:"] {
            #expect(throws: (any Error).self) { try Document(input, format: .taskPaper) }
        }
        for input in ["  - 缺父项", "- 根\n    - 跳级", "- 根\n \t- 混合缩进"] {
            #expect(throws: (any Error).self) { try Document(input, format: .markdown) }
        }
    }

    @Test func markdownCannotSilentlyReparentTasksAfterAProject() throws {
        let tree = try Document("项目:\n\t- 组内\n- 组外", format: .taskPaper)
        #expect(tree.rows.map(\.depth) == [0, 1, 0])
        #expect(throws: (any Error).self) { try tree.render(.markdown) }
    }

    @Test func byteAndHierarchyLimitsAndCancellation() async throws {
        let repeated = "界"
        let oversized = "- 有效\n" + String(repeating: repeated, count: Document.inputLimit / repeated.utf8.count + 1)
        #expect(oversized.count < Document.inputLimit && oversized.utf8.count > Document.inputLimit)
        for format in Document.Format.allCases {
            #expect(throws: (any Error).self) { try Document(oversized, format: format) }
        }
        let count = SOPOutline.Policy.limit
        let full = Array(repeating: "- 步骤", count: count).joined(separator: "\n")
        #expect(try Document(full, format: .taskPaper).rows.count == count)
        #expect(throws: (any Error).self) { try Document(full + "\n- 额外步骤", format: .taskPaper) }
        let chain = (0..<PlanPolicy.maxDepth).map { String(repeating: "\t", count: $0) + "- 步骤" }
        let nested = chain.joined(separator: "\n")
        #expect(try Document(nested, format: .taskPaper).rows.count == PlanPolicy.maxDepth)
        let extra = String(repeating: "\t", count: PlanPolicy.maxDepth) + "- 超限"
        #expect(throws: (any Error).self) { try Document(nested + "\n" + extra, format: .taskPaper) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Document(full, format: .taskPaper)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let tree = try Document(full, format: .taskPaper)
        let render = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try tree.render(.markdown)
        }
        await #expect(throws: CancellationError.self) { try await render.value }
    }
}
