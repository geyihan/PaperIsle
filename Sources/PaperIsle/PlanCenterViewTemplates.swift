import SwiftUI
import IsleCore
import OSLog

struct PlannerViewTemplateRequest: Identifiable {
    let id = UUID()
    let version: UUID
    let current: PlannerViewTemplate?
}

extension PlannerViewTemplate {
    private typealias UI = PlannerTemplateUI

    var detail: String {
        var parts: [String]
        switch page {
        case .calendar(let scope, let timeline, let unfinished, let dailyReview):
            parts = [PlannerSmartView.Target.calendar.label, scope.rawValue]
            if scope == .review { parts.append(dailyReview ? UI.daily : UI.weekly) }
            if scope == .day || scope == .week {
                let time = scope == .week ? UI.gridLabel : UI.timeLabel
                parts.append(timeline ? time : UI.listLabel)
            }
            if unfinished { parts.append(UI.unfinished) }
            if !timeline && scope != .month && scope != .review {
                parts.append(PlannerDisplayPolicy.label(sort, board: false))
            }
        case .board(let unit, let subset, let completed):
            parts = [PlannerSmartView.Target.taskBoard.label, unit.rawValue, subset.rawValue,
                     completed ? UI.showDone : UI.hideDone, sort.rawValue]
        case .quadrants(let display):
            let date: String = switch display.range {
            case .period(let unit): unit.rawValue
            case .horizon(let horizon): horizon.rawValue
            }
            parts = [PlannerSmartView.Target.quadrants.label, date, display.grouping.rawValue,
                     display.showCompleted ? UI.showDone : UI.hideDone, PlannerDisplayPolicy.label(sort, board: false)]
            if display.hideUnavailable { parts.append(UI.available) }
            if display.showRail { parts.append(UI.rail) }
        }
        return parts.joined(separator: UI.separator)
    }
}

extension PlanCenter {
    var viewTemplateEntry: some View {
        Button(PlannerTemplateUI.views, systemImage: PlannerTemplateUI.symbol) {
            guard permitsViewTemplate, viewTemplateRequest == nil else { return }
            viewTemplateRequest = .init(version: store.generation, current: currentLayout())
        }
        .disabled(!permitsViewTemplate)
    }

    private func currentLayout() -> PlannerViewTemplate? {
        let page: PlannerViewTemplate.Page
        let sort: TaskBoardSortPreset
        switch section {
        case .calendar:
            page = .calendar(filter.scope, timeline: request.timeline,
                             unfinished: request.onlyUnfinished, dailyReview: filter.isDailyReview)
            sort = .resolve(calendarSortRaw)
        case .taskBoard:
            let period = boardSession.board.period
            page = .board(period.unit, period.subset, completed: boardShowsDone || period.subset == .done)
            sort = .resolve(boardSortRaw)
        case .quadrants:
            let state = boardSession.quadrants
            guard let config = state.configuration(over: store.preferences.quadrantConfig) else { return nil }
            page = .quadrants(.init(config: config, period: state.period))
            sort = .resolve(quadrantSortRaw)
        default: return nil
        }
        return PlannerViewTemplate(name: PlannerTemplateUI.captureView, page: page, sort: sort)
    }

    func templateSheet(_ input: PlannerViewTemplateRequest) -> some View {
        let capture: ((String) throws -> PlannerViewTemplate)? = input.current.map { original in
            { name in
                try validateTemplateRequest(input)
                return PlannerViewTemplate(name: name, page: original.page, sort: original.sort)
            }
        }
        return PlannerTemplateSheet<PlannerViewTemplate>(title: PlannerTemplateUI.views,
            hint: PlannerTemplateUI.viewHelp, home: store.reportHome, captureTitle: PlannerTemplateUI.captureView,
            presets: { PlannerViewTemplate.Preset.allCases.map(\.template) }, detail: { $0.detail }, capture: capture,
            apply: { try applyLayout($0, from: input) }).paperTint()
    }

    private func validateTemplateRequest(_ input: PlannerViewTemplateRequest) throws {
        guard input.id == viewTemplateRequest?.id, permitsViewTemplate else { throw PlannerTemplateUI.stale }
        try store.checkRevision(input.version)
    }

    private func applyLayout(_ value: PlannerViewTemplate, from input: PlannerViewTemplateRequest) throws {
        try validateTemplateRequest(input)
        try value.validate()
        let now = Date.now
        // Resolve everything that could fail before mutating the open session.
        switch value.page {
        case .calendar(let scope, let timeline, let unfinished, _):
            let next = try value.calendarFilter(from: filter, now: now)
            if scope == .day { dayMode = timeline ? PlanRequest.dayTimeline : PlannerDisplayPolicy.list }
            if scope == .week { weekMode = timeline ? PlanRequest.weekGrid : PlannerDisplayPolicy.columns }
            if !timeline && scope != .month && scope != .review { calendarSortRaw = value.sort.rawValue }
            onlyUnfinished = unfinished
            weekBreakdown = nil
            goalSelection = nil
            focusedTaskID = nil
            filter = next
            section = .calendar
        case .board(_, _, let completed):
            let period = try value.boardPeriod(now: now)
            let query = boardSession.board.query
            boardSession.restoreBoard()
            boardSession.board = .init(period: period, query: query, time: now)
            boardSortRaw = value.sort.rawValue
            boardShowsDone = completed
            boardDisplayRevision = UUID()
            section = .taskBoard
        case .quadrants(let layout):
            let (config, period) = try layout.applying(to: store.preferences.quadrantConfig, now: now)
            let previous = boardSession.quadrants
            boardSession.restoreQuadrants()
            boardSession.quadrants = .init(query: previous.query, railQuery: previous.railQuery,
                selected: previous.selected, railOpen: config.showUnassignedRail && previous.railOpen,
                display: config, period: period, time: now)
            quadrantSortRaw = value.sort.rawValue
            section = .quadrants
        }
        if inspector.item != nil { inspector.close() }
        clearFeedback()
        appliedTemplatePage = section
        savePageState()
        PlanArchivePolicy.log.info("Applied planner layout template")
    }
}
