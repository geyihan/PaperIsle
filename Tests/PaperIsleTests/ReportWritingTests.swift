import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("日报和周报一键写作")
struct ReportWritingTests {
    private enum Fixture {
        static let material = "实际完成 2 项\n核对书单\n布置阅读角"
        static let revised = "已核对书单并布置阅读角。"
        static let reportTitle = "工作日报 · 2026-12-15"
        static let project = PlanFacet(id: "reading", path: ["隐藏目录", "隐藏项目"])
        static let hidden = "隐藏"
        static let date = DateComponents(year: 2026, month: 12, day: 15)
    }

    private func original() throws -> PlanReport {
        var writer = PlanReport.Writer()
        try writer.append(Fixture.material)
        return try writer.finish(title: Fixture.reportTitle)
    }

    @Test("素材逐行限制字符和 UTF-8 字节，超限、空白或异常时不截断")
    func capacity() throws {
        var input = ReportWritingMaterial()
        try input.append("  \r\n\t")
        #expect(throws: Problem.self) { try input.finish() }
        #expect(throws: Problem.self) { try input.append("材料\u{0}未完成") }
        let full = String(repeating: "书", count: AppleWritingPolicy.maxInput)
        try input.append(String(full.dropLast(2)))
        try input.append("册")
        #expect(try input.finish() == String(full.dropLast(2)) + "\n册")
        #expect(throws: Problem.self) { try input.append("超") }
        let bytes = String(repeating: "e\u{301}\u{301}", count: AppleWritingPolicy.maxInput)
        var oversized = ReportWritingMaterial()
        #expect(throws: Problem.self) { try oversized.append(bytes) }
    }

    @Test("日历日报和周报使用排期范围与原统计，明细剔除失联、未选项目、备注和原因")
    func calendarScope() throws {
        let cal = PlanPolicy.calendar
        let date = try #require(cal.date(from: Fixture.date))
        let prior = try #require(cal.date(byAdding: .day, value: -1, to: date))
        let next = try #require(cal.date(byAdding: .day, value: 1, to: date))
        let rows = [
            PlanItem(title: "整理书单", status: .done, planned: date, original: prior, completed: next,
                     project: Fixture.project, note: "隐藏备注",
                     moves: [.init(from: prior, to: date, reason: "隐藏原因", at: prior)]),
            PlanItem(title: "调整座位", planned: date, due: next, extra: true, project: Fixture.project),
            PlanItem(title: "隐藏失联", origin: .omniFocus, planned: date, project: Fixture.project,
                     remoteID: "missing", missing: true),
            PlanItem(title: "隐藏取消", status: .cancelled, planned: date, project: Fixture.project),
            PlanItem(title: "隐藏其他项目", planned: date),
            PlanItem(title: "下个排期", planned: next, project: Fixture.project)
        ]
        for scope in [PlanScope.day, .week] {
            let filter = PlanFilter(scope: scope, focus: date, selected: [Fixture.project.id])
            let page = try PlanProjection.make(items: rows, preferences: .init(group: .project), filter: filter)
            let result = try PlanReport.writingMaterial(page: page, filter: filter)
            let preview = try PlanReport.make(page: page, filter: filter, group: .project, includeReasons: true)
            #expect(!result.contains("来源未找到") && !preview.markdown.contains("来源未找到"))
            #expect(preview.markdown.contains("隐藏原因"))
            #expect(result.hasPrefix(preview.title))
            #expect(result.contains(PlanReport.Format.summary(page.stats, scope: scope).clean))
            #expect(result.contains("整理书单") && result.contains("调整座位"))
            #expect(result.contains("临时工作") && result.contains("截止") && result.contains("改至"))
            #expect(result.contains("下个排期") == (scope == .week))
            for token in [Fixture.hidden, Fixture.project.id, rows[0].id.uuidString] {
                #expect(!result.contains(token))
            }
            var changed = filter
            changed.selected = []
            #expect(throws: Problem.self) { try PlanReport.writingMaterial(page: page, filter: changed) }
        }
    }

    @Test("月报、未排期和原计划复盘不进入日报或周报写作，畸形计划拒绝生成")
    func allowedModes() throws {
        let date = try #require(PlanPolicy.calendar.date(from: Fixture.date))
        let row = PlanItem(title: "示例条目", planned: date)
        for scope in [PlanScope.month, .unscheduled, .review] {
            let filter = PlanFilter(scope: scope, focus: date)
            let page = try PlanProjection.make(items: [row], preferences: .init(), filter: filter)
            #expect(ReportWritingScope(calendar: scope) == nil)
            #expect(throws: Problem.self) { try PlanReport.writingMaterial(page: page, filter: filter) }
        }
        let filter = PlanFilter(scope: .week, focus: date)
        let page = try PlanProjection.make(items: [row, row], preferences: .init(), filter: filter)
        #expect(throws: Problem.self) { try PlanReport.writingMaterial(page: page, filter: filter) }
    }

    @Test("混合来源核对绑定原预览，草稿重建、来源变化或撤销后禁止使用")
    func consent() throws {
        let id = UUID(), next = UUID()
        var consent = CustomerReportConsent()
        func make() throws -> ReportWritingTicket {
            try ReportWritingTicket(scope: .day, preview: id, sources: .all, consent: consent)
        }
        #expect(throws: Problem.self) { try make() }
        #expect(throws: Problem.self) {
            try ReportWritingTicket(scope: .week, preview: nil, sources: nil, consent: consent)
        }
        consent.set(true, for: id)
        let ticket = try make()
        let request = try ReportWritingRequest(ticket: ticket, text: Fixture.material)
        let source = try original()
        #expect(ticket.matches(preview: id, sources: .all, consent: consent))
        #expect(!ticket.matches(preview: id, sources: nil, consent: consent))
        #expect(!ticket.matches(preview: id, sources: .omni, consent: consent))
        let result = try request.applying(Fixture.revised, to: source, preview: id, sources: .all, consent: consent)
        #expect(result.body == Fixture.revised && source.body == Fixture.material)
        #expect(!consent.allows(.all, preview: next))
        consent.set(true, for: next)
        #expect(throws: Problem.self) {
            try request.applying(Fixture.revised, to: source, preview: next, sources: .all, consent: consent)
        }
        consent.set(false, for: nil)
        #expect(throws: Problem.self) {
            try request.applying(Fixture.revised, to: source, preview: id, sources: .all, consent: consent)
        }
    }

    @Test("整篇写作稿只保留报告标题，剪贴板、文件和笔记使用同一份转义正文")
    func outputSafety() throws {
        let id = UUID()
        let consent = CustomerReportConsent()
        let ticket = try ReportWritingTicket(scope: .week, preview: id, sources: nil, consent: consent)
        let request = try ReportWritingRequest(ticket: ticket, text: Fixture.material)
        let source = try original()
        let hostile = "# 伪标题\r\n[链接](https://example.org)\n\n<script>示例</script>\n- [ ] 待办"
        let result = try request.applying(hostile, to: source, preview: id, sources: nil, consent: consent)
        let note = try result.draft()
        #expect(result.title == source.title && result.title == note.title && result.filename == source.filename)
        #expect(result.markdown == "# " + source.title + "\n\n" + result.body && result.body == note.body)
        #expect(result.body.contains("伪标题") && result.body.contains("\n\n"))
        for unsafe in ["\n# ", "](", "https://", "<script>", "\n- [ ]", "实际完成"] {
            #expect(!result.markdown.contains(unsafe))
        }
        #expect(source.body == Fixture.material)
    }

    @Test("整篇写作不套用单栏上限，空、未改动和无效结果不能覆盖预览")
    func validateResult() throws {
        let id = UUID()
        let consent = CustomerReportConsent()
        let source = try original()
        for scope in [ReportWritingScope.day, .week] {
            let ticket = try ReportWritingTicket(scope: scope, preview: id, sources: nil, consent: consent)
            let request = try ReportWritingRequest(ticket: ticket, text: Fixture.material)
            let full = String(repeating: "新", count: AppleWritingPolicy.maxInput)
            func apply(_ text: String) throws -> PlanReport {
                try request.applying(text, to: source, preview: id, sources: nil, consent: consent)
            }
            #expect(try apply(full).body == full)
            #expect(try apply(source.title + "\n" + Fixture.revised).body == Fixture.revised)
            #expect(try apply("# " + source.title + "\r\n" + Fixture.revised).body == Fixture.revised)
            #expect(throws: Problem.self) { try apply(source.title) }
            for value in ["", " \t", "非法\u{0}字符", full + "越"] {
                #expect(throws: Problem.self) { try ReportWritingRequest(ticket: ticket, text: value) }
                #expect(throws: Problem.self) { try apply(value) }
            }
            #expect(throws: Problem.self) { try apply("\n" + Fixture.material) }
            #expect(source.body == Fixture.material)
        }
    }
}
