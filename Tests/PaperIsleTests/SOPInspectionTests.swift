import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 检查保留已完成分支")
struct SOPInspectionTests {
    @Test func inlineFormattingCannotIntroduceTaskProperties() throws {
        for title in ["`@flagged`", "**@due(2027-01-01)**", "[@done](https://example.invalid)", "@tags(**甲**)"] {
            #expect(throws: Problem.self) { try SOPOutline("- 核对 " + title, inspecting: true) }
        }
        let row = try #require(SOPOutline("- **核对** [文档](https://example.invalid) @flagged").nodes.first)
        #expect(row.title == "核对 文档 @flagged")
    }

    @Test func completionAndInheritedExclusionHaveDifferentMeanings() throws {
        let text = """
        # 主流程
        ## 已归档
        - [x] 父项
          - [ ] 子项
            - [X] 孙项
        ## 未归档
        - [x] 旧项
        - [ ] 继续
          - 复核
        # 空组
        """
        let outline = try SOPOutline(text)
        let rows = outline.inspectionNodes
        try #require(rows.count == 10)
        #expect(rows.map(\.line) == Array(1...10))
        #expect(rows.map(\.depth) == [0, 1, 2, 3, 4, 1, 2, 2, 3, 0])
        #expect(rows.map(\.done) == [false, false, true, false, true, false, true, false, false, false])
        #expect(rows.map(\.skipped) == [false, true, true, true, true, false, true, false, false, true])
        #expect(rows[3].parentID == rows[2].id && rows[4].parentID == rows[3].id)
        #expect(rows[5].parentID == rows[0].id && rows[7].parentID == rows[5].id)
        #expect(outline.nodes == rows.filter { !$0.skipped })
        #expect(outline.nodes.map(\.title) == ["主流程", "未归档", "继续", "复核"])
        #expect(outline.excludedSteps == 4)
        let inspection = try SOPOutline(text, inspecting: true)
        #expect(inspection.inspectionNodes == rows && inspection.nodes == outline.nodes)
    }

    @Test func fullyCheckedTreeOnlyOpensForInspectionAndRetainsUTF16Locations() throws {
        let text = "# 𠮷野\r\n- [x] **完成**\r\n\t- [ ] [未完成](https://example.invalid)\r\n- [x] 收尾"
        #expect(throws: (any Error).self) { try SOPOutline(text) }
        let outline = try SOPOutline(text, inspecting: true)
        let rows = outline.inspectionNodes
        try #require(rows.count == 4)
        #expect(outline.nodes.isEmpty && outline.excludedSteps == 3)
        #expect(rows.map(\.title) == ["𠮷野", "完成", "未完成", "收尾"])
        #expect(rows.map(\.done) == [false, true, false, true])
        #expect(rows.allSatisfy { $0.skipped })
        #expect(rows[2].id == (text as NSString).range(of: "\t- [ ]").location)
        #expect(rows[2].parentID == rows[1].id)
        #expect(outline.matches(text) && outline.edition == SOPBinding.edition(text))
        #expect(throws: (any Error).self) { try SOPOutline("> - [x] 引用\n~~~\n- 示例\n~~~", inspecting: true) }
    }

    @Test func taskPaperCompletionCannotResurrectAWholeGroupOrStripOtherAttributes() throws {
        let text = """
        # 交付 @done
        ## 子组
        - 尚未执行
        # 实施
        - 复核 @tags(甲, 乙) @done(2028-02-29 12:30) @estimate(30m)
          - 子项
        - 通知 @DONE
        - 未完成 @tags(仍需 @done 说明) @done
        - 寄给 a@done.example
        - 普通 @doneLater
        """
        let tree = try SOPOutline(text, inspecting: true)
        let rows = tree.inspectionNodes
        try #require(rows.count == 10)
        #expect(rows.map(\.done) == [true, false, false, false, true, false, true, true, false, false])
        #expect(rows[0].title == "交付" && rows[1].skipped && rows[2].skipped)
        #expect(rows[4].title == "复核 @tags(甲, 乙) @estimate(30m)" && rows[5].skipped)
        #expect(rows[7].title == "未完成 @tags(仍需 @done 说明)")
        #expect(tree.nodes.map(\.title) == ["实施", "寄给 a@done.example", "普通 @doneLater"])
        #expect(tree.excludedSteps == 5)
        for rejected in ["- [ ] 仍待处理 @done", "- 过期 @done(2027-02-29)", "- 重复 @done @done"] {
            #expect(throws: (any Error).self) { try SOPOutline(rejected, inspecting: true) }
        }
    }

    @Test func skippedRowsStillCountTowardEveryLimit() throws {
        let limit = SOPOutline.Policy.limit
        let full = Array(repeating: "- [x] 完成", count: limit).joined(separator: "\n")
        #expect(try SOPOutline(full, inspecting: true).inspectionNodes.count == limit)
        #expect(throws: (any Error).self) { try SOPOutline(full + "\n- 新增", inspecting: true) }
        #expect(throws: (any Error).self) { try SOPOutline(full + "\n- 新增") }
        let tooDeep = (0...PlanPolicy.maxDepth).map { String(repeating: "\t", count: $0) + "- [x] 子项" }
        let long = String(repeating: "字", count: PlanPolicy.maxTitle + 1)
        for text in [tooDeep.joined(separator: "\n"), "- [x] " + long, "- [x] 父项\n  - " + long,
                     "- [x] 分组\n    - 跳级", "- [x] 归档\n  - [ ] "] {
            #expect(throws: (any Error).self) { try SOPOutline(text, inspecting: true) }
        }
    }

    @Test func completionRemovalUsesTheParsedTokenAndRetainsOtherOpaqueFields() throws {
        let literal = "@owner(甲 @done 说明)  @estimate(30m)"
        let body = "- 复核 " + literal + " @DONE(2028-02-29) @flagged\n- 通知 " + literal
        let rows = try SOPOutline(body, inspecting: true).inspectionNodes
        try #require(rows.count == 2)
        #expect(rows[0].title == "复核 " + literal + " @flagged")
        #expect(rows[0].done && rows[0].skipped)
        #expect(rows[1].title == "通知 " + literal)
        #expect(!rows[1].done && !rows[1].skipped)
    }
}
