import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("用户选择的 SOP 大纲")
struct SOPOutlineTests {
    @Test func hierarchySkipsCompletedBranchesAndEmptyGroups() throws {
        let body = """
        # **流程**
        ## 空组
        - [x] 已经完成
          - 不能复活
            - [ ] 也不导入
        ## 实施
        1. [准备](https://example.invalid/hidden)
          * [ ] 复核
          + 复核
        2) 交付
        # 附录
        说明正文
        """
        let outline = try SOPOutline(body)
        let nodes = outline.nodes
        try #require(nodes.count == 6)
        #expect(nodes.map(\.title) == ["流程", "实施", "准备", "复核", "复核", "交付"])
        #expect(nodes.map(\.depth) == [0, 1, 2, 3, 3, 2])
        #expect(nodes.map(\.parentID) == [nil, nodes[0].id, nodes[1].id, nodes[2].id, nodes[2].id, nodes[1].id])
        #expect(Set(nodes.map(\.id)).count == nodes.count)
        #expect(nodes.map(\.line) == [1, 6, 7, 8, 9, 10])
        #expect(outline.excludedSteps == 3)
        #expect(nodes.first?.kind == .heading && nodes.last?.kind == .step)
        #expect(!nodes.contains { $0.title.contains("hidden") })
    }

    @Test func codeQuotesTablesAndProseNeverBecomeSteps() throws {
        let body = """
        > - 引用
        ~~~md
        # 围栏
        - 代码
        ~~~
        | 字段 | 内容 |
        | --- | --- |
        | 步骤 | - 表格 |
        普通说明
        - 执行
        - [X] 跳过
        """
        let result = try SOPOutline(body)
        #expect(result.nodes.map(\.title) == ["执行"])
        #expect(result.excludedSteps == 1)
    }

    @Test func exactSourceAndUTF16Locations() throws {
        let text = "# 𠮷野\r\n- café\r\n\t- 子项"
        let outline = try SOPOutline(text)
        try #require(outline.nodes.count == 3)
        #expect(outline.nodes.last?.parentID == outline.nodes[1].id)
        #expect(outline.nodes[1].id == (text as NSString).range(of: "- café").location)
        #expect(outline.matches(text))
        #expect(!outline.matches(text.decomposedStringWithCanonicalMapping))
        #expect(!outline.matches(text + "\n"))
    }

    @Test func rejectInvalidInputsWithoutPartialResults() {
        for body in ["", "说明", "# 空组", "- [x] 完成", "  - 缺上级", "- 一级\n    - 跳级",
                     "- 一级\n - 奇数缩进", "- 一级\n \t- 混合缩进", "- 有效\n- ", "# \n- 步骤",
                     "- 控制\u{0}符", "- " + String(repeating: "x", count: PlanPolicy.maxTitle + 1)] {
            #expect(throws: (any Error).self) { try SOPOutline(body) }
        }
    }

    @Test func exactBoundsAndCancellation() async throws {
        let count = SOPOutline.Policy.limit
        let body = Array(repeating: "- 步骤", count: count).joined(separator: "\n")
        #expect(try SOPOutline(body).nodes.count == count)
        #expect(throws: (any Error).self) { try SOPOutline("# 额外分组\n" + body) }
        let chain = (0..<PlanPolicy.maxDepth).map { String(repeating: "\t", count: $0) + "- 子项" }
        let nested = chain.joined(separator: "\n")
        #expect(try SOPOutline(nested).nodes.count == PlanPolicy.maxDepth)
        #expect(throws: (any Error).self) { try SOPOutline("# 上级\n" + nested) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try SOPOutline(body)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
