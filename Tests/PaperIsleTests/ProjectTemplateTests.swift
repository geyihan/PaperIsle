import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目模板变量、日历与实例隔离")
struct ProjectTemplateTests {
    private enum Sample {
        static let customer = "示例客户"
        static let project = "测试项目"
        static let labels = ["实施方案", "环境记录", "问题清单", "验收记录", "交付报告"]
        static let task = "- [ ] 核对交付内容"
        static let utc: Calendar = {
            var result = Calendar(identifier: .gregorian)
            result.timeZone = .gmt
            return result
        }()
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12,
                      calendar: Calendar = Sample.utc) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }

    private func make(_ pattern: String, customer: String = Sample.customer, project: String = Sample.project,
                      start: Date? = nil, calendar: Calendar = Sample.utc) throws -> ProjectTemplate {
        try ProjectTemplate(pattern: pattern, customer: customer, project: project,
                            start: start ?? date(2028, 1, 31), calendar: calendar)
    }

    @Test func independentProposalsHaveFiveDocumentsAndAnImportableFirstTree() throws {
        let first = try make(ProjectTemplate.example)
        let second = try make(ProjectTemplate.example, project: "另一项目")
        #expect(first.id != second.id && first.version == second.version)
        #expect(first.version == SOPBinding.edition(ProjectTemplate.example))
        #expect(try make(ProjectTemplate.example + "\n" + Sample.task).version != first.version)
        let ids = Set(first.documents.map(\.id))
        #expect(ids.count == Sample.labels.count && ids.isDisjoint(with: second.documents.map(\.id)))
        #expect(first.documents.count == Sample.labels.count)
        #expect(Set(first.documents.map { Organization.key($0.title) }).count == first.documents.count)
        for (page, label) in zip(first.documents, Sample.labels) {
            #expect(page.title.contains(Sample.customer) && page.title.contains(Sample.project))
            #expect(page.title.hasSuffix(label))
            #expect(!page.body.contains("{{") && !page.body.contains("另一项目"))
            try MarkdownPolicy.validate(page.body)
        }
        let body = try #require(first.documents.first?.body)
        let outline = try SOPOutline(body)
        let tree = try TaskPaperDocument(body, format: .markdown)
        #expect(outline.nodes.contains { $0.kind == .step })
        #expect(outline.nodes.count == tree.rows.count)
        #expect(body.contains("2028-01-31") && body.contains("2028-02-01") && body.contains("2028-02-07"))
    }

    @Test func offsetsUseTheOriginalDateAndClampMonthEnd() throws {
        let pattern = "- [ ] {{客户名称}} {{项目名称}} {{开始日期-1w}} @due({{开始日期+1m}})"
        let value = try make(pattern)
        let body = try #require(value.documents.first?.body)
        #expect(body == "- [ ] 示例客户 测试项目 2028-01-24 @due(2028-02-29)")
        let row = try #require(TaskPaperDocument(body, format: .markdown).rows.first)
        #expect(row.fields.due == "2028-02-29")
        let previous = try make("- {{开始日期-1m}} {{开始日期-1d}}", start: date(2027, 3, 31))
        #expect(previous.documents.first?.body == "- 2027-02-28 2027-03-30")
    }

    @Test func localCivilDaysSurviveBothDSTTransitionsButNotDeletedDates() throws {
        var zone = Sample.utc
        zone.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let transition = "- {{开始日期}} {{开始日期+1d}}"
        let spring = try make(transition, start: date(2026, 3, 7, hour: 23, calendar: zone), calendar: zone)
        #expect(spring.documents.first?.body == "- 2026-03-07 2026-03-08")
        let fall = try make(transition, start: date(2026, 11, 1, hour: 0, calendar: zone), calendar: zone)
        #expect(fall.documents.first?.body == "- 2026-11-01 2026-11-02")
        zone.timeZone = try #require(TimeZone(identifier: "Pacific/Apia"))
        let beforeSkip = try date(2011, 12, 29, calendar: zone)
        #expect(throws: Problem.self) { try make(transition, start: beforeSkip, calendar: zone) }
    }

    @Test func malformedTokensAndOutOfRangeDatesCannotProducePartialResults() throws {
        for field in ["{{任意字段}}", "{{客户名称", "{{开始日期+1y}}", "{{开始日期 +1w}}", "{{开始日期+1000d}}",
                      "{{开始日期1d}}", "{{开始日期+1.5m}}", "{{}}", "}}", "{{{{项目名称}}}}"] {
            #expect(throws: Problem.self) { try make("- 核对 " + field) }
        }
        for date in [Date.distantPast, .distantFuture, Date(timeIntervalSinceReferenceDate: .nan)] {
            #expect(throws: Problem.self) { try make(Sample.task, start: date) }
        }
        let first = try date(PlanPolicy.minYear, 1, 1)
        let last = try date(PlanPolicy.maxYear, 12, 31)
        #expect(throws: Problem.self) { try make("- {{开始日期-1d}}", start: first) }
        #expect(throws: Problem.self) { try make("- {{开始日期+1d}}", start: last) }
    }

    @Test func namesCannotInjectMarkupPathsOrTaskMetadata() {
        for name in ["", " ", " 前导", "项目\n- [ ] 新任务", "甲\r乙", "甲\u{2028}乙", "- 新任务", "1. 新任务",
                     "甲 @done", "@due(today)", "# 章节", "甲{{开始日期}}", "a/b", "a\\b", "..", "a:b",
                     "a／b", "x[链接]", "甲 · 乙", String(repeating: "字", count: Policy.maxName)] {
            #expect(throws: Problem.self) { try make(ProjectTemplate.example, project: name) }
            #expect(throws: Problem.self) { try make(ProjectTemplate.example, customer: name) }
        }
        #expect(throws: Problem.self) { try make("- [{{客户名称}}] 事项\n- 其他", customer: "x") }
        #expect(throws: Problem.self) { try make("- 事项 @{{项目名称}}\n- 其他", project: "done") }
        #expect(throws: Problem.self) { try make("- 事项 @tags({{项目名称}})", project: "A, B") }
    }

    @Test func invalidTreesAndOversizedExpansionsAreRejected() {
        for pattern in ["", "只有说明", "# 只有标题", "- [x] 已完成", "  - 缺上级", "- 任务 @due(2027-02-29)",
                        "- 任务 @estimate(0m)", "- [ ] 任务 @done", String(repeating: "a", count: Policy.maxNote + 1),
                        "- " + String(repeating: "{{项目名称}}", count: PlanPolicy.maxTitle)] {
            #expect(throws: Problem.self) { try make(pattern) }
        }
    }
}
