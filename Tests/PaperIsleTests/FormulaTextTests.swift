import Foundation
import Testing
@testable import PaperIsle

@Suite("本地公式与高亮")
struct FormulaTextTests {
    @Test("识别有界公式，不执行命令，不展开未知或不完整标记")
    func bounded() {
        #expect(FormulaText.render("x^2+y_1") == "x²+y₁")
        #expect(FormulaText.render(#"\frac{\alpha}{\sqrt{b}}"#) == "(α)/(√(b))")
        #expect(FormulaText.render(#"\sum_{i=1}^n"#) == "∑ᵢ₌₁ⁿ")
        for value in ["", " ", "x^", "x_{", "\\", "x_{}", "x\nz", #"\input{file}"#,
                      String(repeating: "{", count: 34), String(repeating: "z", count: 1_025)] {
            #expect(FormulaText.render(value) == nil)
        }
    }

    @Test("跳过转义、货币、代码与链接目标，混排仍保留绝对位置")
    func protectedText() throws {
        let tick = MarkdownFormat.code.rawValue
        let fence = String(repeating: tick, count: 3)
        let source = ["𠮷 ==标记== $x^2$", #"\$not$ $15 至 $25"#, tick + "$x$ ==a==" + tick,
                      "[链接](a$b$)", fence, "---", "$x$ ==a==", fence, "* * *", "$$y_1$$"]
            .joined(separator: "\r\n")
        let parsed = try LiveMarkdown(source)
        let spans = parsed.lines.flatMap(\.spans)
        let math = spans.filter { $0.style == .formula }.map { (source as NSString).substring(with: $0.range) }
        #expect(math == ["$x^2$", "$$y_1$$"])
        #expect(spans.filter { $0.style == .highlight }.count == 1)
        #expect(parsed.lines.filter { $0.block == .rule }.count == 1)
    }

    @Test("相邻行的分隔线独立排版，预览保留未知公式和代码")
    func preview() throws {
        let blocks = MarkdownPreviewBlock.parse("==高亮== $x^2$\n---\n$\\unknown{a}$").compactMap(\.paragraph)
        try #require(blocks.count == 3)
        #expect(String(blocks[0].writingText.characters) == "高亮 x²")
        #expect(String(blocks[2].writingText.characters) == "$\\unknown{a}$")
    }
}
