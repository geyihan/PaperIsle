import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("即时编辑 · 划词格式工具条")
struct WritingSelectionToolsTests {
    private typealias Layout = WritingSelectionPolicy

    private enum Sample {
        static let unicode = "𠮷e\u{301}👍🏽"
        static let table = "名称 | 进度\r\n:--- | ---:\r\n资料 | 完毕"
        static let fence = String(repeating: MarkdownFormat.code.rawValue, count: 3)
        static let visible = NSRect(x: 12, y: 410, width: 420, height: 180)
        static let line = NSSize(width: 54, height: 23)
    }

    private func allowed(_ phrase: String, in source: String) throws -> Bool {
        let range = (source as NSString).range(of: phrase)
        let selected = try #require(WritingTextSelection(in: source, range: range, revision: UUID()))
        return Layout.allows(selected, in: try LiveMarkdown(source))
    }

    @Test("仅显示短单行正文，允许完整的非 BMP 和组合字符")
    func selectionLimits() throws {
        let text = "标题\r\n" + Sample.unicode + "正文\n结尾"
        #expect(try allowed(Sample.unicode, in: text))
        #expect(try !allowed("标题\r\n" + Sample.unicode, in: text))
        #expect(try !allowed("正文\n", in: text))
        #expect(try !allowed("  ", in: "前  后"))
        #expect(try !allowed("前\t后", in: "前\t后"))
        let maximum = String(repeating: "文", count: Policy.maxQuery)
        #expect(try allowed(maximum, in: maximum))
        #expect(try !allowed(maximum + "字", in: maximum + "字"))
        #expect(WritingInlineCommand.all.map(\.format) == [.bold, .italic, .strike, .code])
    }

    @Test("表头、分隔行、数据、引用内围栏以及未闭合围栏不显示工具条")
    func protectedRegions() throws {
        let source = [Sample.table, "> ~~~", "> 引用代码", "> ~~~", "正常段落",
                      Sample.fence + "swift", "未闭合代码"].joined(separator: "\n")
        for value in ["名称", ":---", "完毕", "~~~", "引用代码", "swift", "未闭合代码"] {
            #expect(try !allowed(value, in: source))
        }
        #expect(try allowed("正常段落", in: source))
    }

    @Test("优先放在选区上面，靠近顶部则放下面，滚动后仍限制在可见矩形内")
    func position() throws {
        let viewport = Sample.visible
        for x in [viewport.minX, viewport.midX, viewport.maxX - Sample.line.width] {
            for y in [viewport.minY, viewport.midY, viewport.maxY - Sample.line.height] {
                let band = NSRect(origin: NSPoint(x: x, y: y), size: Sample.line)
                let bar = try #require(Layout.frame(for: band, in: viewport))
                #expect(viewport.contains(bar))
                #expect(!band.intersects(bar))
                if y == viewport.minY { #expect(bar.minY > band.maxY) }
                else { #expect(bar.maxY < band.minY) }
            }
        }
    }

    @Test("放不下、空选区和部分滚出视口时不遮挡正文")
    func insufficientSpace() {
        let viewport = Sample.visible
        let band = NSRect(origin: viewport.origin, size: Sample.line)
        let short = NSRect(origin: viewport.origin, size: NSSize(width: viewport.width, height: Layout.size.height))
        let narrow = NSRect(origin: viewport.origin, size: NSSize(width: Layout.size.width, height: viewport.height))
        #expect(Layout.frame(for: .zero, in: viewport) == nil)
        #expect(Layout.frame(for: band.offsetBy(dx: .zero, dy: -Layout.padding), in: viewport) == nil)
        #expect(Layout.frame(for: band, in: short) == nil)
        #expect(Layout.frame(for: band, in: narrow) == nil)
    }
}
