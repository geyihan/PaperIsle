import Foundation

struct PlannerPageStateSignature: Equatable {
    let boardPeriod: TaskBoardPeriod
    let boardQuery: String
    let boardTop: [TaskBoardLane?: UUID]
    let quadrantPeriod: TaskBoardPeriod?
    let quadrantQuery: String
    let quadrantRailQuery: String
    let quadrantSelected: PlanQuadrant
    let quadrantRailOpen: Bool
    let quadrantPositions: [PlanQuadrant?: PlanQuadrantCard.Position]
}

extension PlanCenter {
    enum PageStateAccess {
        case pending, temporary, ready
    }

    private var pageStateStore: PlannerPageStateStore {
        PlannerPageStateStore(home: store.reportHome)
    }

    private func stateSection(_ value: PlannerPageStateStore.Section) -> Section {
        switch value {
        case .calendar: .calendar
        case .gantt: .gantt
        case .projects: .projects
        case .today: .today
        case .quadrants: .quadrants
        case .taskBoard: .taskBoard
        case .goals: goalsEntryVisible ? .goals : .calendar
        }
    }

    var pageStateSignature: PlannerPageStateSignature {
        .init(boardPeriod: boardSession.board.period, boardQuery: boardSession.board.query,
              boardTop: boardSession.board.top, quadrantPeriod: boardSession.quadrants.period,
              quadrantQuery: boardSession.quadrants.query,
              quadrantRailQuery: boardSession.quadrants.railQuery,
              quadrantSelected: boardSession.quadrants.selected,
              quadrantRailOpen: boardSession.quadrants.railOpen,
              quadrantPositions: boardSession.quadrants.positions)
    }

    func restorePageStateIfNeeded() {
        guard pageStateAccess == .pending else { return }
        defer { pageStateAccess = .ready }
        guard restoresPageState else {
            PlanWorkflow.log.debug("Skipped planner page state restore for explicit navigation")
            return
        }
        guard let state = pageStateStore.load() else { return }
        if let value = state.section {
            let restored = stateSection(value)
            if restored != .projects || model.omniEnabled { sheetSection = restored }
        }
        state.apply(to: boardSession)
        PlanWorkflow.log.debug("Restored planner page state, embedded=\(embedded, privacy: .public)")
    }

    func savePageState() {
        guard pageStateAccess == .ready, !inlineDraftContext.isActive else { return }
        let value = PlannerPageStateStore.State(section: embedded ? nil : section,
                                                board: boardSession.board,
                                                quadrants: boardSession.quadrants)
        pageStateStore.save(value)
    }
}
