import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
struct WeekVarianceListTests {
    private enum Fixture {
        static let narrow: CGFloat = 360, wide: CGFloat = 660, scale: CGFloat = 1
        static let planned = "周初计划", actual = "本周投入", result = "本周结果"
        static let title = String(repeating: "整理学习笔记并跟进项目进度", count: 8)
        static let live = WeekVarianceList.Row(id: UUID(), title: title, planned: "3 段 · 2h",
                                               actual: "1h 30m", result: "已移出本周",
                                               tone: .warm, canOpen: true)
        static let archived = WeekVarianceList.Row(id: UUID(), title: "归档任务", planned: "1h",
                                                   actual: "45m", result: "已完成",
                                                   tone: .normal, canOpen: false)
    }

    private func list(_ rows: [WeekVarianceList.Row], open: @escaping (UUID) -> Void = { _ in }) -> WeekVarianceList {
        WeekVarianceList(rows: rows, plannedTitle: Fixture.planned, actualTitle: Fixture.actual,
                         resultTitle: Fixture.result, open: open)
    }

    @Test("仅当前页可打开的任务触发回调")
    func activation() {
        var opened = [UUID]()
        let view = list([Fixture.live, Fixture.archived]) { opened.append($0) }
        view.activate(Fixture.archived.id)
        view.activate(UUID())
        view.activate(Fixture.live.id)
        #expect(opened == [Fixture.live.id])
    }

    @Test("长标题窄屏分行，宽屏紧凑显示，空页保留提示")
    func layout() throws {
        _ = NSApplication.shared
        let page = list([Fixture.live, Fixture.archived])
        let wide = try render(page, width: Fixture.wide)
        let narrow = try render(page, width: Fixture.narrow)
        let empty = try render(list([]), width: Fixture.narrow)
        #expect(narrow.height > wide.height)
        #expect(wide.height > empty.height)
    }

    private func render(_ page: WeekVarianceList, width: CGFloat) throws -> CGImage {
        let renderer = ImageRenderer(content: page)
        renderer.scale = Fixture.scale
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        let image = try #require(renderer.cgImage)
        #expect(image.width > .zero && CGFloat(image.width) <= width * Fixture.scale)
        #expect(image.height > .zero)
        return image
    }
}
