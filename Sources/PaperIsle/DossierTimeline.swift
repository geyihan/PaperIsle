import Foundation
import IsleCore
import OSLog

/// Historical observations and current milestones share the delivery scope.
/// Dates on the current schedule do not establish when the schedule was edited.
struct ProjectDossierTimeline: Sendable {
    private enum Policy {
        static let events = 80, changes = 40, milestones = 40
        static let increment = 1
        static let projectName = "项目名称"
    }

    static let eventLimit = Policy.events
    static let changeLimit = Policy.changes
    static let milestoneLimit = Policy.milestones

    struct Event: Identifiable, Equatable, Sendable {
        enum Kind: String, Sendable {
            case projectCreated, projectReviewed, taskCreated, taskCompleted, scheduleChanged

            var label: String {
                switch self {
                case .projectCreated: "创建项目"
                case .projectReviewed: "最近一次项目回顾"
                case .taskCreated: "创建任务"
                case .taskCompleted: "完成任务"
                case .scheduleChanged: "排期变更"
                }
            }
        }

        /// Distinct occurrences and moves may share their title and timestamp.
        struct ID: Hashable, Sendable {
            fileprivate let taskID: UUID?
            fileprivate let kind: Kind
            fileprivate let date: Date
            fileprivate let moveIndex: Int?
        }

        var id: ID { ID(taskID: taskID, kind: kind, date: date, moveIndex: moveIndex) }
        let taskID: UUID?
        let title: String
        let date: Date
        let kind: Kind
        let move: DossierTimelineMoves.Kind?
        let from: Date?
        let to: Date?
        fileprivate let moveIndex: Int?

        fileprivate init(taskID: UUID?, title: String, date: Date, kind: Kind,
                         move: DossierTimelineMoves.Kind? = nil, from: Date? = nil,
                         to: Date? = nil, moveIndex: Int? = nil) {
            self.taskID = taskID
            self.title = title
            self.date = date
            self.kind = kind
            self.move = move
            self.from = from
            self.to = to
            self.moveIndex = moveIndex
        }

        fileprivate static func newest(_ lhs: Self, _ rhs: Self) -> Bool { lhs.date > rhs.date }
    }

    struct Milestone: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let planned: Date?
        let due: Date?
        let completed: Date?
        let done: Bool
        let overdue: Bool

        /// Keep overdue work visible even if its planned day is absent.
        fileprivate static func prioritized(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.done != rhs.done { return !lhs.done }
            if lhs.done { return (lhs.completed ?? .distantPast) > (rhs.completed ?? .distantPast) }
            if lhs.overdue != rhs.overdue { return lhs.overdue }
            if lhs.overdue { return (lhs.due ?? .distantFuture) < (rhs.due ?? .distantFuture) }
            return (lhs.planned ?? lhs.due ?? .distantFuture) < (rhs.planned ?? rhs.due ?? .distantFuture)
        }
    }

    let taskCount: Int
    let undatedCompletions: Int
    let eventCount: Int
    let events: [Event]
    let milestoneCount: Int
    let milestones: [Milestone]
    let moves: DossierTimelineMoves
    let changes: [Event]

    init(delivery: ProjectDelivery, project: OmniCatalog.Project, items: [PlanItem], now: Date,
         taskMeta: [String: OmniCatalog.TaskMeta]? = nil) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems, delivery.records.count <= items.count,
              (taskMeta?.count ?? .zero) <= PlanPolicy.maxRemote, TaskLinkPolicy.validID(project.id),
              delivery.projectID == project.id, delivery.name == project.name else {
            throw PlanArchivePolicy.invalidSync
        }
        try PlanPolicy.check(project.name, Policy.projectName, limit: PlanPolicy.maxFacet)
        try PlanPolicy.validateDate(project.addedAt)
        try PlanPolicy.validateDate(project.lastReviewDate)

        let selected = Set(delivery.records.map(\.id))
        guard selected.count == delivery.records.count, selected.count == delivery.totals.count else {
            throw PlanArchivePolicy.invalidSync
        }
        var byOccurrence = [UUID: PlanItem]()
        for item in items where selected.contains(item.reviewIdentity) {
            try Task.checkCancellation()
            guard item.project?.id == project.id, item.status.countsAsWork, !item.missing,
                  byOccurrence.updateValue(item, forKey: item.reviewIdentity) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
            try item.validate()
        }

        var history = Preview(limit: Self.eventLimit, order: Event.newest)
        var schedule = Preview(limit: Self.changeLimit, order: Event.newest)
        var markers = Preview(limit: Self.milestoneLimit, order: Milestone.prioritized)
        var analysis = DossierTimelineMoves()
        if let created = project.addedAt, created <= now {
            history.append(Event(taskID: nil, title: project.name, date: created, kind: .projectCreated))
        }
        if let reviewed = project.lastReviewDate, reviewed <= now {
            history.append(Event(taskID: nil, title: project.name, date: reviewed, kind: .projectReviewed))
        }

        for record in delivery.records {
            try Task.checkCancellation()
            guard let item = byOccurrence[record.id], item.title == record.title, item.origin == record.origin,
                  item.moves.count == record.changes, (item.status == .done) == record.done,
                  item.completed.flatMap({ $0 <= now ? $0 : nil }) == record.completed,
                  (!record.done && item.due.map { $0 < now } == true) == record.overdue else {
                throw PlanArchivePolicy.invalidSync
            }
            if let remoteID = item.remoteID, let meta = taskMeta?[remoteID] {
                try meta.validate()
                if let created = meta.addedAt, created <= now {
                    history.append(Event(taskID: record.id, title: record.title, date: created, kind: .taskCreated))
                }
            }
            if let completed = record.completed {
                history.append(Event(taskID: record.id, title: record.title, date: completed, kind: .taskCompleted))
            }
            if record.milestone {
                markers.append(Milestone(id: record.id, title: record.title, planned: record.planned, due: item.due,
                                         completed: record.completed, done: record.done, overdue: record.overdue))
            }
            try analysis.record(item, now: now) { index, move, kind in
                let event = Event(taskID: record.id, title: record.title, date: move.at, kind: .scheduleChanged,
                                  move: kind, from: move.from, to: move.to, moveIndex: index)
                schedule.append(event)
                history.append(event)
            }
        }
        try Task.checkCancellation()
        guard markers.count == delivery.totals.milestones, schedule.count == analysis.total else {
            throw PlanArchivePolicy.invalidSync
        }
        taskCount = delivery.totals.count
        undatedCompletions = delivery.totals.undated
        eventCount = history.count
        events = history.finish()
        changes = schedule.finish()
        moves = analysis
        milestoneCount = markers.count
        milestones = markers.finish()
        ReportPolicy.log.info("Built project timeline, events=\(history.count, privacy: .public), changes=\(schedule.count, privacy: .public), unresolved=\(analysis.unknown, privacy: .public)")
    }

    /// Count the entire stream, keeping at most two display windows in memory.
    /// Stable sorting retains the validated source order for equal timestamps.
    private struct Preview<Element> {
        let limit: Int
        let order: (Element, Element) -> Bool
        private(set) var count = Int.zero
        private var buffer = [Element]()

        init(limit: Int, order: @escaping (Element, Element) -> Bool) {
            self.limit = limit
            self.order = order
        }

        mutating func append(_ value: Element) {
            count += Policy.increment
            buffer.append(value)
            if buffer.count >= limit + limit { trim() }
        }

        mutating func finish() -> [Element] {
            trim()
            return buffer
        }

        private mutating func trim() {
            buffer.sort(by: order)
            if buffer.count > limit { buffer.removeLast(buffer.count - limit) }
        }
    }
}
