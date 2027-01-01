import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("视图模板的范围和隐私")
struct PlannerViewTemplateTests {
    private typealias View = PlannerViewTemplate
    private typealias Store = PlannerTemplateStore<View>

    private enum Sample {
        static let current = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let later = Date(timeIntervalSinceReferenceDate: 810_000_000)
        static let folder = "exampleFolder", project = "exampleProject", tag = "exampleTag"
        static let parent = "exampleParent", important = "exampleImportant"
        static let newParent = "changedParent", newTag = "changedTag", newRule = "changedImportant"
        static let name = "项目排期", invalidSort = "unsupportedOrder"
        static let privateFields = ["customer", "query", "focus", "tagIDs", "classification", "selected",
                                    "source", "railQuery", "target", "positions"]
        static let sortField = "sort"
        static let config = PlanQuadrantConfig(parentTagID: parent, tagIDs: [.q1: tag],
            groupMode: .flat, horizon: .nextSevenDays, showCompleted: false, hideUnavailable: true,
            showUnassignedRail: true, classification: .init(mode: .deadline, importantTagIDs: [important]))
    }

    @Test("应用当日动态取日首，仅改变日历范围，不扩大客户和来源选择")
    func scopedCalendar() throws {
        let customer = OmniCustomerScope(folderID: Sample.folder, projectID: Sample.project, tagID: Sample.tag)
        let original = PlanFilter(scope: .review, focus: Sample.current, source: .omniFocus,
                                  selected: [Sample.tag], reviewDay: true, hideUnavailable: true, customer: customer)
        let template = View.Preset.focus.template
        for now in [Sample.current, Sample.later] {
            var expected = original
            expected.focus = PlanPolicy.calendar.startOfDay(for: now)
            expected.scope = .day
            expected.reviewDay = false
            #expect(try template.calendarFilter(from: original, now: now) == expected)
        }
        #expect(throws: Problem.self) { try template.calendarFilter(from: original, now: .distantPast) }
        #expect(throws: Problem.self) { try template.boardPeriod(now: Sample.current) }
    }

    @Test("已完成看板按应用月份定位，禁止同时隐藏已完成列")
    func completedBoard() throws {
        let template = View.Preset.review.template
        #expect(template.page == .board(.month, .done, completed: true))
        for now in [Sample.current, Sample.later] {
            let period = try template.boardPeriod(now: now)
            #expect(period == TaskBoardPeriod(unit: .month, focus: PlanPolicy.calendar.startOfDay(for: now), subset: .done))
        }
        #expect(throws: Problem.self) { try template.boardPeriod(now: .distantFuture) }
        #expect(throws: Problem.self) { try template.calendarFilter(from: .init(), now: Sample.current) }
        let invalid = View(name: Sample.name, page: .board(.day, .done, completed: false), sort: .manual)
        #expect(throws: Problem.self) { try invalid.boardPeriod(now: Sample.current) }
    }

    @Test("四象限只替换显示配置，保留应用时的分级标签和规则")
    func quadrantScope() throws {
        let current = PlanQuadrantConfig(parentTagID: Sample.newParent, tagIDs: [.q2: Sample.newTag],
            horizon: .today, classification: .init(mode: .flaggedDeadline, importantTagIDs: [Sample.newRule]))
        let layout = View.Quadrants(config: Sample.config, period: nil)
        let (result, period) = try layout.applying(to: current, now: Sample.current)
        var expected = Sample.config
        expected.parentTagID = current.parentTagID
        expected.tagIDs = current.tagIDs
        expected.classification = current.classification
        #expect(result == expected)
        #expect(period == nil)

        let cursor = TaskBoardPeriod(unit: .week, focus: Sample.current)
        let dated = View.Quadrants(config: Sample.config, period: cursor)
        let (updated, next) = try dated.applying(to: current, now: Sample.later)
        expected.horizon = .currentWeek
        #expect(updated == expected)
        #expect(next == TaskBoardPeriod(unit: .week, focus: PlanPolicy.calendar.startOfDay(for: Sample.later)))
        var invalid = current
        invalid.parentTagID = Sample.newTag
        #expect(throws: Problem.self) { try layout.applying(to: nil, now: Sample.current) }
        #expect(throws: Problem.self) { try layout.applying(to: invalid, now: Sample.current) }
        #expect(throws: Problem.self) { try dated.applying(to: current, now: .distantFuture) }
    }

    @Test("未排期智能视图另存后仍为无日期，切换分级规则后保留新绑定")
    func unscheduledQuadrants() throws {
        var state = PlannerBoardSession.Quadrants()
        let cursor = TaskBoardPeriod(unit: .day, focus: Sample.current, subset: .unscheduled)
        state.setRange(cursor, saved: Sample.config)
        let config = try #require(state.configuration(over: Sample.config))
        #expect(state.period == nil)
        let captured = View.Quadrants(config: config, period: state.period)
        #expect(captured.range == .horizon(.noDate))
        var latest = Sample.config
        latest.classification = .init(mode: .flaggedDeadline, importantTagIDs: [Sample.newRule])
        #expect(state.configuration(over: latest)?.classification == latest.classification)
        let (applied, next) = try captured.applying(to: latest, now: Sample.later)
        #expect(next == nil && applied.horizon == .noDate)
        #expect(applied.classification == latest.classification)
    }

    @Test("所有内置模板通过校验，可编解码并重新应用")
    func builtIns() throws {
        for preset in View.Preset.allCases {
            let value = preset.template
            try value.validate()
            let restored = try JSONDecoder().decode(View.self, from: JSONEncoder().encode(value))
            #expect(restored == value)
            switch restored.page {
            case .calendar: _ = try restored.calendarFilter(from: .init(), now: Sample.current)
            case .board: _ = try restored.boardPeriod(now: Sample.current)
            case .quadrants(let layout): _ = try layout.applying(to: Sample.config, now: Sample.current)
            }
        }
    }

    @Test("拒绝非法显示组合和未知排序枚举")
    func invalidTemplates() throws {
        let invalid: [View.Page] = [
            .calendar(.month, timeline: true, unfinished: false, dailyReview: false),
            .calendar(.week, timeline: false, unfinished: false, dailyReview: true),
            .calendar(.review, timeline: false, unfinished: true, dailyReview: false)
        ]
        for page in invalid {
            let candidate = View(name: Sample.name, page: page, sort: .manual)
            #expect(throws: Problem.self) { try candidate.validate() }
        }
        let data = try JSONEncoder().encode(View.Preset.week.template)
        var payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload[Sample.sortField] = Sample.invalidSort
        let damaged = try JSONSerialization.data(withJSONObject: payload)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(View.self, from: damaged) }
    }

    @Test("自定义模板可回读，不落盘原始项目标签、规则、搜索词或定位时间")
    func localPrivacy() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let period = TaskBoardPeriod(unit: .day, focus: Sample.current)
        let layout = View.Quadrants(config: Sample.config, period: period)
        let template = View(name: Sample.name, page: .quadrants(layout), sort: .project)
        let store = Store(home: home)
        _ = try store.adding(template, to: store.read())
        #expect(try Store(home: home).read().values == [template])
        let data = try Data(contentsOf: home.appending(path: View.archiveFile))
        let content = String(decoding: data, as: UTF8.self)
        for value in [Sample.folder, Sample.project, Sample.tag, Sample.parent, Sample.important] {
            #expect(!content.contains(value))
        }
        for key in Sample.privateFields {
            #expect(!content.contains("\"\(key)\""))
        }
    }
}
