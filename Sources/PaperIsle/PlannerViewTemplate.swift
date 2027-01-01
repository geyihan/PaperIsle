import Foundation
import IsleCore

extension PlanScope: Codable {}
extension TaskBoardSortPreset: Codable {}
extension TaskBoardPeriod.Unit: Codable {}
extension TaskBoardPeriod.Subset: Codable {}

/// Templates describe presentation only. No task, source selection, customer,
/// query, actual date, OmniFocus ID or calendar grant belongs in this file.
struct PlannerViewTemplate: PlannerTemplateRecord {
    static let archiveFile = "planner-view-templates.json"
    static let missingConfig = Problem("请先在四象限完成分级设置，再应用视图模板。")
    private static let invalid = Problem("视图模板的日期范围和显示方式不匹配。")
    private static let field = "视图模板名称"

    enum Range: Codable, Equatable, Sendable {
        case horizon(PlanQuadrantHorizon)
        case period(TaskBoardPeriod.Unit)
    }

    struct Quadrants: Codable, Equatable, Sendable {
        let range: Range
        let grouping: PlanQuadrantGroupMode
        let showCompleted: Bool
        let hideUnavailable: Bool
        let showRail: Bool

        init(config: PlanQuadrantConfig, period: TaskBoardPeriod?) {
            range = period.map { .period($0.unit) } ?? .horizon(config.horizon)
            grouping = config.groupMode
            showCompleted = config.showCompleted
            hideUnavailable = config.hideUnavailable
            showRail = config.showUnassignedRail
        }

        /// Always start with current rule bindings, even if they changed after
        /// the template was saved. A preset cannot authorize external writes.
        func applying(to source: PlanQuadrantConfig?, now: Date) throws -> (PlanQuadrantConfig, TaskBoardPeriod?) {
            guard var config = source else { throw PlannerViewTemplate.missingConfig }
            try PlanPolicy.validateDate(now)
            try config.validate()
            let period: TaskBoardPeriod?
            switch range {
            case .horizon(let horizon):
                config.horizon = horizon
                period = nil
            case .period(let unit):
                period = TaskBoardPeriod(unit: unit, focus: PlanPolicy.calendar.startOfDay(for: now))
                switch unit {
                case .day: config.horizon = .today
                case .week: config.horizon = .currentWeek
                case .month: break // Month is a cursor only, not a saved default horizon.
                }
            }
            config.groupMode = grouping
            config.showCompleted = showCompleted
            config.hideUnavailable = hideUnavailable
            config.showUnassignedRail = showRail
            try period?.validate()
            try config.validate()
            return (config, period)
        }
    }

    enum Page: Codable, Equatable, Sendable {
        case calendar(PlanScope, timeline: Bool, unfinished: Bool, dailyReview: Bool)
        case board(TaskBoardPeriod.Unit, TaskBoardPeriod.Subset, completed: Bool)
        case quadrants(Quadrants)
    }

    let id: UUID
    let name: String
    let page: Page
    let sort: TaskBoardSortPreset

    init(id: UUID = UUID(), name: String, page: Page, sort: TaskBoardSortPreset) {
        self.id = id
        self.name = name
        self.page = page
        self.sort = sort
    }

    func validate() throws {
        try PlanPolicy.check(name, Self.field, limit: PlannerTemplateStore<Self>.maxName)
        switch page {
        case .calendar(let scope, let timeline, let unfinished, let dailyReview):
            guard !timeline || scope == .day || scope == .week,
                  !dailyReview || scope == .review, !unfinished || scope != .review else { throw Self.invalid }
        case .board(_, let subset, let completed):
            guard subset != .done || completed else { throw Self.invalid }
        case .quadrants: break
        }
    }

    func calendarFilter(from original: PlanFilter, now: Date) throws -> PlanFilter {
        try validate()
        try PlanPolicy.validateDate(now)
        guard case .calendar(let scope, _, _, let dailyReview) = page else { throw Self.invalid }
        var result = original
        result.focus = PlanPolicy.calendar.startOfDay(for: now)
        result.scope = scope
        result.reviewDay = dailyReview
        return result
    }

    func boardPeriod(now: Date) throws -> TaskBoardPeriod {
        try validate()
        try PlanPolicy.validateDate(now)
        guard case .board(let unit, let subset, _) = page else { throw Self.invalid }
        let result = TaskBoardPeriod(unit: unit, focus: PlanPolicy.calendar.startOfDay(for: now), subset: subset)
        try result.validate()
        return result
    }

    enum Preset: String, CaseIterable, Identifiable {
        case focus = "今日专注", week = "本周时间网格", short = "本周短任务", review = "本月已完成"
        case urgent = "今日按截止日", organize = "未排期整理"
        var id: Self { self }

        var template: PlannerViewTemplate {
            let page: Page
            let sort: TaskBoardSortPreset
            switch self {
            case .focus:
                page = .calendar(.day, timeline: false, unfinished: true, dailyReview: false)
                sort = .deadline
            case .week:
                page = .calendar(.week, timeline: true, unfinished: false, dailyReview: false)
                sort = .manual
            case .short:
                page = .board(.week, .period, completed: false)
                sort = .estimate
            case .review:
                page = .board(.month, .done, completed: true)
                sort = .manual
            case .urgent, .organize:
                let config = PlanQuadrantConfig(groupMode: self == .urgent ? .dueDate : .project,
                                                horizon: self == .urgent ? .today : .noDate,
                                                showCompleted: false, showUnassignedRail: self == .organize)
                page = .quadrants(.init(config: config, period: nil))
                sort = self == .urgent ? .deadline : .project
            }
            return PlannerViewTemplate(name: rawValue, page: page, sort: sort)
        }
    }
}
