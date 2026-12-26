import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("侧栏菜单对齐")
struct SidebarLabelTests {
    @Test func statusOnlyAppearsForIndexingAndFallback() throws {
        #expect(IndexStatus.ready.notice == nil)
        #expect(IndexStatus.working.notice == IndexStatus.working.rawValue)
        #expect(IndexStatus.fallback.notice == IndexStatus.fallback.rawValue)
        let prior = try JSONDecoder().decode(SidebarIcon.self, from: Data(#""checklist""#.utf8))
        #expect(prior == .legacyChecklist)
        #expect(prior.rawValue == "checklist")
    }

    private enum Sample {
        static let title = "全部文档"
        static let symbols = [
            "doc.on.doc", "clock", "bookmark", "doc.badge.clock", Workbench.checklistSymbol,
            "highlighter", "doc.on.clipboard", "tray", "folder.badge.person.crop", "square.and.arrow.down",
            "pin.fill", "magnifyingglass", "line.3.horizontal.decrease.circle", "number"
        ]
        static let counts: [Int?] = [nil, 0, 1, 1234]
        static let pendingDrafts = 135
        static let pendingUpdates = 3180
    }

    // Ask SwiftUI for the proposed layout only. No window, bitmap or font-specific snapshot.
    private func measure<V: View>(_ view: V, width: CGFloat? = nil) throws -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        var result: CGSize?
        renderer.render { size, _ in result = size }
        return try #require(result)
    }

    @Test("同一标题换用不同宽度的符号，图标列与标题间距保持一致")
    func intrinsicWidths() throws {
        let text = try measure(Text(Sample.title))
        let expected = text.width + SidebarLayout.inset * 2 + SidebarLayout.iconWidth + SidebarLayout.gap
        for symbol in Sample.symbols {
            let row = SidebarLabel(title: Sample.title, symbol: symbol)
            let size = try measure(row)
            #expect(abs(size.width - expected) <= 1, "\(symbol) · \(size.width)")
            #expect(size.height == SidebarLayout.rowHeight)
        }
    }

    @Test("切换选中状态和计数时，行高与可用宽度稳定")
    func rowBounds() throws {
        let width = Desktop.sidebarWidth - 2 * SidebarLayout.outerInset
        let expected = CGSize(width: width, height: SidebarLayout.rowHeight)
        for active in [false, true] {
            for count in Sample.counts {
                for (title, symbol, emphasized) in [("草稿箱", "doc.badge.clock", false),
                                                    ("订阅更新", "tray", true),
                                                    ("按条件收集文档…", "line.3.horizontal.decrease.circle", false),
                                                    ("标签名称很长时应优先保留右侧的数量", "number", false)] {
                    let row = SidebarLabel(title: title, symbol: symbol, active: active,
                                           count: count, emphasizedCount: emphasized)
                    let size = try measure(row, width: width)
                    #expect(size == expected)
                }
            }
        }
    }

    @Test("简白侧栏常用入口与更多入口对齐，草稿和订阅分别保留完整计数")
    func plainShortcuts() throws {
        let available = PaperLayout.sideWidth - 2 * PlainSidebarLayout.outerInset
        let activity = SidebarActivity(drafts: Sample.pendingDrafts, updates: Sample.pendingUpdates)
        let empty = SidebarActivity(drafts: .zero, updates: .zero)
        #expect(empty.isEmpty && empty.detail.isEmpty)
        #expect(activity.detail.contains(String(Sample.pendingDrafts)))
        #expect(activity.detail.contains(String(Sample.pendingUpdates)))
        for symbol in [PlanPolicy.symbol, Workbench.checklistSymbol, PlainSidebarLayout.moreSymbol] {
            let row = SidebarLabel(title: PlainSidebarLayout.more, symbol: symbol)
                .environment(\.paperStyle, .plain)
            let title = try measure(Text(PlainSidebarLayout.more))
            let size = try measure(row)
            let expected = title.width + PlainSidebarLayout.inset + SidebarLayout.inset +
                SidebarLayout.iconWidth + PlainSidebarLayout.gap
            #expect(abs(size.width - expected) <= 1)
            #expect(size.height == PlainSidebarLayout.rowHeight)
        }
        for counters in [empty, activity] {
            let more = SidebarLabel(title: PlainSidebarLayout.more, symbol: PlainSidebarLayout.moreSymbol,
                                    activity: counters).environment(\.paperStyle, .plain)
            #expect(try measure(more).width <= available)
            #expect(try measure(more, width: available) == CGSize(width: available, height: PlainSidebarLayout.rowHeight))
        }
    }
}
