import Foundation
import IsleCore
import OSLog

/// A versioned, workspace-local snapshot of navigation state. It deliberately
/// excludes task data and one-shot navigation targets.
struct PlannerPageStateStore {
    enum ArchivePolicy: LocalArchivePolicy {
        static let file = "planner-page-state.json"
        static let schema = 1
        static let maxBytes = 128 * 1024
        static let unavailable = Problem("无法安全写入或读取页面状态。")
        static let stale = Problem("页面状态已变化，未覆盖原文件。")
        static let requiresPrivateMode = true
    }

    enum Policy {
        static let file = ArchivePolicy.file
        static let schema = ArchivePolicy.schema
        static let maxBytes = ArchivePolicy.maxBytes
        static let maxQueryLength = PlanPolicy.maxTitle
        static let maxCollection = PlanPolicy.maxItems
        static let log = Logger(subsystem: "PaperIsle", category: "PlannerPageState")
    }

    enum Section: String, Codable, Sendable {
        case calendar, gantt, projects, today, quadrants, taskBoard, goals

        var restoredSection: PlanCenter.Section {
            switch self {
            case .calendar, .goals: .calendar
            case .gantt: .gantt
            case .projects: .projects
            case .today: .today
            case .quadrants: .quadrants
            case .taskBoard: .taskBoard
            }
        }
    }

    struct Period: Codable, Equatable, Sendable {
        let unit: String
        let focus: Date
        let subset: String

        init(_ value: TaskBoardPeriod) {
            unit = value.unit.rawValue
            focus = value.focus
            subset = value.subset.rawValue
        }

        init(unit: String, focus: Date, subset: String) {
            self.unit = unit
            self.focus = focus
            self.subset = subset
        }

        func resolve() -> TaskBoardPeriod? {
            guard let unit = TaskBoardPeriod.Unit(rawValue: unit),
                  let subset = TaskBoardPeriod.Subset(rawValue: subset),
                  (try? PlanPolicy.validateDate(focus)) != nil else { return nil }
            let value = TaskBoardPeriod(unit: unit, focus: focus, subset: subset)
            return (try? value.validate()) == nil ? nil : value
        }
    }

    struct Board: Codable, Equatable, Sendable {
        struct Top: Codable, Equatable, Sendable {
            let lane: String?
            let id: UUID
        }

        let period: Period
        let query: String
        let top: [Top]
    }

    struct QuadrantPosition: Codable, Equatable, Sendable {
        let quadrant: String?
        let toggled: [String]
        let folded: [UUID]
        let top: UUID?
    }

    struct Quadrants: Codable, Equatable, Sendable {
        let period: Period?
        let query: String
        let railQuery: String
        let selected: String
        let railOpen: Bool
        let positions: [QuadrantPosition]
    }

    struct State: Codable, Equatable, Sendable {
        let schema: Int
        let section: Section?
        let board: Board?
        let quadrants: Quadrants?

        init(section: Section?, board: Board?, quadrants: Quadrants?,
             schema: Int = Policy.schema) {
            self.schema = schema
            self.section = section
            self.board = board
            self.quadrants = quadrants
        }
    }

    let home: URL

    init(home: URL) {
        self.home = home
    }

    var url: URL { home.appendingPathComponent(Policy.file, isDirectory: false) }

    func load() -> State? {
        do {
            let archive = try LocalArchiveFile<ArchivePolicy>(home: home)
            guard let data = try archive.read() else { return nil }
            let value = try JSONDecoder().decode(State.self, from: data)
            try validate(value)
            return value
        } catch {
            Policy.log.debug("Planner page state ignored: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func save(_ value: State) {
        do {
            try validate(value)
            let data = try JSONEncoder().encode(value)
            guard data.count <= Policy.maxBytes else { throw Validation.oversized }
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let archive = try LocalArchiveFile<ArchivePolicy>(home: home)
            let baseline = try archive.read()
            try archive.publish(data, replacing: baseline)
        } catch {
            Policy.log.error("Planner page state was not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    enum Validation: Error {
        case schema
        case oversized
        case invalid
    }

    private func validate(_ value: State) throws {
        guard value.schema == Policy.schema else { throw Validation.schema }
        if let section = value.section { _ = section }
        if let board = value.board {
            guard board.period.resolve() != nil, validQuery(board.query), board.top.count <= Policy.maxCollection else {
                throw Validation.invalid
            }
            var seen = Set<UUID>()
            var lanes = Set<TaskBoardLane?>()
            for item in board.top {
                let lane = item.lane.flatMap(TaskBoardLane.init(rawValue:))
                guard item.lane == nil || lane != nil,
                      seen.insert(item.id).inserted,
                      lanes.insert(lane).inserted else { throw Validation.invalid }
            }
        }
        if let quadrants = value.quadrants {
            guard validQuery(quadrants.query), validQuery(quadrants.railQuery),
                  PlanQuadrant(rawValue: quadrants.selected) != nil,
                  quadrants.period?.resolve() != nil || quadrants.period == nil,
                  quadrants.positions.count <= PlanQuadrant.allCases.count + 1 else {
                throw Validation.invalid
            }
            var seen = Set<PlanQuadrant?>()
            for position in quadrants.positions {
                let quadrant = position.quadrant.flatMap(PlanQuadrant.init(rawValue:))
                guard position.quadrant == nil || quadrant != nil,
                      seen.insert(quadrant).inserted,
                      position.toggled.count <= Policy.maxCollection,
                      position.folded.count <= Policy.maxCollection,
                      Set(position.toggled).count == position.toggled.count,
                      Set(position.folded).count == position.folded.count else { throw Validation.invalid }
            }
        }
    }

    private func validQuery(_ value: String) -> Bool {
        value.count <= Policy.maxQueryLength && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

extension PlannerPageStateStore.State {
    init(section: PlanCenter.Section?, board: PlannerBoardSession.Board,
         quadrants: PlannerBoardSession.Quadrants) {
        self.init(section: section.map { value in
            switch value {
            case .calendar: .calendar
            case .gantt: .gantt
            case .projects: .projects
            case .today: .today
            case .quadrants: .quadrants
            case .taskBoard: .taskBoard
            }
        }, board: .init(period: .init(board.period), query: board.query,
                        top: board.top.map { .init(lane: $0.key?.rawValue, id: $0.value) }),
        quadrants: .init(period: quadrants.period.map(PlannerPageStateStore.Period.init),
                         query: quadrants.query, railQuery: quadrants.railQuery,
                         selected: quadrants.selected.rawValue, railOpen: quadrants.railOpen,
                         positions: quadrants.positions.map { key, value in
                             .init(quadrant: key?.rawValue,
                                   toggled: value.toggled.sorted(),
                                   folded: value.folded.sorted { $0.uuidString < $1.uuidString },
                                   top: value.top)
                         }))
    }

    @MainActor
    func apply(to session: PlannerBoardSession) {
        if let board, let period = board.period.resolve() {
            session.board.period = period
            session.board.query = board.query
            session.board.top = Dictionary(uniqueKeysWithValues: board.top.compactMap { item in
                guard let lane = item.lane.flatMap(TaskBoardLane.init(rawValue:)) else {
                    return (nil as TaskBoardLane?, item.id)
                }
                return (lane, item.id)
            })
        }
        if let quadrants, let selected = PlanQuadrant(rawValue: quadrants.selected) {
            session.quadrants.query = quadrants.query
            session.quadrants.railQuery = quadrants.railQuery
            session.quadrants.selected = selected
            session.quadrants.railOpen = quadrants.railOpen
            session.quadrants.period = quadrants.period?.resolve()
            session.quadrants.positions = Dictionary(uniqueKeysWithValues: quadrants.positions.map { item in
                let key = item.quadrant.flatMap(PlanQuadrant.init(rawValue:))
                var value = PlanQuadrantCard.Position()
                value.toggled = Set(item.toggled)
                value.folded = Set(item.folded)
                value.top = item.top
                return (key, value)
            })
        }
        session.refreshDates(now: .now, zone: .current)
    }
}
