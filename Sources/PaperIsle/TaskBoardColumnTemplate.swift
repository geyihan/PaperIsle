import Foundation
import IsleCore

struct TaskBoardColumnTemplate: Codable, Identifiable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let id: TaskBoardLane
        let title: String
        let limit: Int?
    }

    private enum Constants {
        static let nameField = "模板名称"
        static let focusDoingLimit = 3
        static let focusReviewLimit = 2
        static let deliveryDoingLimit = 5
        static let deliveryReviewLimit = 3
        static let studyDoingLimit = 2
        static let deliveryTitles = (queue: "需求池", doing: "实施中", review: "待验收", waiting: "待反馈")
        static let studyTitles = (queue: "待学习", doing: "学习中", waiting: "待答疑", review: "待复习")
    }

    enum Preset: String, CaseIterable, Identifiable, Sendable {
        case standard = "默认看板", focus = "专注执行", delivery = "交付流程", study = "学习计划"

        var id: Self { self }

        private var entries: [Entry] {
            switch self {
            case .standard:
                TaskBoardLane.allCases.map { Entry(id: $0, title: $0.name, limit: nil) }
            case .focus:
                [
                    Entry(id: .queue, title: TaskBoardLane.queue.name, limit: nil),
                    Entry(id: .doing, title: TaskBoardLane.doing.name, limit: Constants.focusDoingLimit),
                    Entry(id: .waiting, title: TaskBoardLane.waiting.name, limit: nil),
                    Entry(id: .review, title: TaskBoardLane.review.name, limit: Constants.focusReviewLimit),
                ]
            case .delivery:
                [
                    Entry(id: .queue, title: Constants.deliveryTitles.queue, limit: nil),
                    Entry(id: .doing, title: Constants.deliveryTitles.doing, limit: Constants.deliveryDoingLimit),
                    Entry(id: .review, title: Constants.deliveryTitles.review, limit: Constants.deliveryReviewLimit),
                    Entry(id: .waiting, title: Constants.deliveryTitles.waiting, limit: nil),
                ]
            case .study:
                [
                    Entry(id: .queue, title: Constants.studyTitles.queue, limit: nil),
                    Entry(id: .doing, title: Constants.studyTitles.doing, limit: Constants.studyDoingLimit),
                    Entry(id: .waiting, title: Constants.studyTitles.waiting, limit: nil),
                    Entry(id: .review, title: Constants.studyTitles.review, limit: nil),
                ]
            }
        }

        func applying(to state: TaskBoardState) throws -> TaskBoardState {
            var templateState = TaskBoardState()
            templateState.columns = TaskBoardColumnTemplate.boardColumns(from: entries)
            return try TaskBoardColumnTemplate(name: rawValue, state: templateState).applying(to: state)
        }
    }

    let id: UUID
    let name: String
    let columns: [Entry]

    private enum CodingKeys: String, CodingKey { case id, name, columns }

    init(id: UUID = UUID(), name: String, state: TaskBoardState) throws {
        try state.validate()
        self.id = id
        self.name = name
        columns = state.columns.map { Entry(id: $0.id, title: $0.title, limit: $0.limit) }
        try validate()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        let expected = TaskBoardLane.allCases.count
        var entries = try container.nestedUnkeyedContainer(forKey: .columns)
        guard entries.count == nil || entries.count == expected else { throw TaskBoardPolicy.invalid }
        var result = [Entry]()
        while !entries.isAtEnd {
            guard result.count < expected else { throw TaskBoardPolicy.invalid }
            result.append(try entries.decode(Entry.self))
        }
        columns = result
        try validate()
    }

    func validate() throws {
        try PlanPolicy.check(name, Constants.nameField, limit: TaskBoardPolicy.maxName)
        guard columns.count == TaskBoardLane.allCases.count else { throw TaskBoardPolicy.invalid }
        var probe = TaskBoardState()
        probe.columns = Self.boardColumns(from: columns)
        try probe.validate()
    }

    func applying(to state: TaskBoardState) throws -> TaskBoardState {
        try validate()
        try state.validate()
        var existing = [TaskBoardLane: TaskBoardState.Column]()
        for column in state.columns {
            guard existing.updateValue(column, forKey: column.id) == nil else {
                throw TaskBoardPolicy.invalid
            }
        }
        var next = state
        next.columns = try columns.map { entry in
            guard var column = existing[entry.id] else { throw TaskBoardPolicy.invalid }
            column.title = entry.title
            column.limit = entry.limit
            return column
        }
        try next.validate()
        return next
    }

    private static func boardColumns(from entries: [Entry]) -> [TaskBoardState.Column] {
        entries.map {
            TaskBoardState.Column(
                id: $0.id, title: $0.title, limit: $0.limit,
                tag: nil, positions: [], followsStatus: nil
            )
        }
    }
}
