import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct TaskBoardColumnTemplateTests {
    private func decodeTemplate(_ object: [String: Any]) throws -> TaskBoardColumnTemplate {
        try JSONDecoder().decode(TaskBoardColumnTemplate.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func withRevision(_ state: TaskBoardState, _ revision: UUID) throws -> TaskBoardState {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        object["revision"] = revision.uuidString
        return try JSONDecoder().decode(TaskBoardState.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func assertRuntimePreserved(from original: TaskBoardState, in updated: TaskBoardState, revision: UUID) throws {
        #expect(updated.revision == revision)
        for col in original.columns {
            let next = try #require(updated.columns.first { $0.id == col.id })
            #expect(next.tag == col.tag && next.positions == col.positions && next.followsStatus == col.followsStatus)
        }
    }

    private func sampleBoard(lanes: [TaskBoardLane], titles: [String], limits: [Int?], tags: [String?], tasks: [UUID], rev: UUID) throws -> TaskBoardState {
        try #require(lanes.count == titles.count && lanes.count == limits.count && lanes.count == tags.count)
        var state = TaskBoardState()
        state.columns = lanes.enumerated().map { i, lane in
            .init(id: lane, title: titles[i], limit: limits[i], tag: tags[i], positions: i == 0 ? tasks : [], followsStatus: i == 0 ? Array(tasks.prefix(1)) : nil)
        }
        return try withRevision(state, rev)
    }

    @Test func captureEncodeDecodeAndReplayPreservesRuntimeState() throws {
        let source = try sampleBoard(lanes: [.review, .queue, .waiting, .doing], titles: ["验收", "收件", "阻塞", "执行"], limits: [2, nil, 4, 3], tags: ["tagA1", "tagB2", nil, nil], tasks: [UUID(), UUID()], rev: UUID())
        let template = try TaskBoardColumnTemplate(id: UUID(), name: "团队模板", state: source)
        let data = try JSONEncoder().encode(template)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["id", "name", "columns"])
        let forbidden: Set<String> = ["revision", "tag", "positions", "followsStatus"]
        for entry in try #require(json["columns"] as? [[String: Any]]) { #expect(forbidden.isDisjoint(with: entry.keys)) }

        let decoded = try JSONDecoder().decode(TaskBoardColumnTemplate.self, from: data)
        #expect(decoded == template)
        let targetRev = UUID()
        let target = try sampleBoard(lanes: TaskBoardLane.allCases, titles: ["旧A", "旧B", "旧C", "旧D"], limits: [10, 10, nil, nil], tags: ["tagC3", "tagD4", nil, nil], tasks: [UUID()], rev: targetRev)
        let applied = try decoded.applying(to: target)
        #expect(applied.columns.map(\.id) == [.review, .queue, .waiting, .doing])
        #expect(applied.columns.map(\.title) == ["验收", "收件", "阻塞", "执行"])
        #expect(applied.columns.map(\.limit) == [2, nil, 4, 3])
        try assertRuntimePreserved(from: target, in: applied, revision: targetRev)
    }

    @Test func presetsApplyExpectedLayoutAndPreserveRuntimeFields() throws {
        typealias P = TaskBoardColumnTemplate.Preset
        let rev = UUID()
        let base = try sampleBoard(lanes: TaskBoardLane.allCases, titles: TaskBoardLane.allCases.map(\.name), limits: [9, 9, 9, 9], tags: ["tagE5", nil, nil, "tagF6"], tasks: [UUID()], rev: rev)
        #expect(Set(P.allCases.map(\.rawValue)).count == P.allCases.count)
        let cases: [(P, [TaskBoardLane], [String], [Int?])] = [
            (.standard, [.queue, .doing, .waiting, .review], ["待处理", "进行中", "等待中", "待验收"], [nil, nil, nil, nil]),
            (.focus, [.queue, .doing, .waiting, .review], ["待处理", "进行中", "等待中", "待验收"], [nil, 3, nil, 2]),
            (.delivery, [.queue, .doing, .review, .waiting], ["需求池", "实施中", "待验收", "待反馈"], [nil, 5, 3, nil]),
            (.study, [.queue, .doing, .waiting, .review], ["待学习", "学习中", "待答疑", "待复习"], [nil, 2, nil, nil]),
        ]
        for (preset, order, titles, limits) in cases {
            #expect(preset.id == preset)
            let next = try preset.applying(to: base)
            #expect(next.columns.map(\.id) == order && next.columns.map(\.title) == titles && next.columns.map(\.limit) == limits)
            try assertRuntimePreserved(from: base, in: next, revision: rev)
        }
    }

    @Test func rejectsInvalidNamesColumnsLimitsAndStates() throws {
        let base = TaskBoardState()
        let tooLongName = String(repeating: "模", count: TaskBoardPolicy.maxName + 1)
        let tooLongTitle = String(repeating: "列", count: TaskBoardPolicy.maxName + 1)
        #expect(throws: (any Error).self) { try TaskBoardColumnTemplate(name: "", state: base) }
        #expect(throws: (any Error).self) { try TaskBoardColumnTemplate(name: "   ", state: base) }
        #expect(throws: (any Error).self) { try TaskBoardColumnTemplate(name: tooLongName, state: base) }

        let cols: [[String: Any]] = TaskBoardLane.allCases.map { ["id": $0.rawValue, "title": $0.name] }
        let badPayloads: [[String: Any]] = [
            ["id": UUID().uuidString, "name": "", "columns": cols],
            ["id": UUID().uuidString, "name": tooLongName, "columns": cols],
            ["id": UUID().uuidString, "name": "少列", "columns": Array(cols.dropLast())],
            ["id": UUID().uuidString, "name": "重列", "columns": [cols[0], cols[0], cols[1], cols[2]]],
            ["id": UUID().uuidString, "name": "重名", "columns": [["id": "queue", "title": "同名"], ["id": "doing", "title": "同名"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
            ["id": UUID().uuidString, "name": "保留名", "columns": [["id": "queue", "title": TaskBoardPolicy.finished], ["id": "doing", "title": "中"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
            ["id": UUID().uuidString, "name": "长列名", "columns": [["id": "queue", "title": tooLongTitle], ["id": "doing", "title": "中"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
            ["id": UUID().uuidString, "name": "零上限", "columns": [["id": "queue", "title": "待", "limit": 0], ["id": "doing", "title": "中"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
            ["id": UUID().uuidString, "name": "负上限", "columns": [["id": "queue", "title": "待", "limit": -1], ["id": "doing", "title": "中"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
            ["id": UUID().uuidString, "name": "超上限", "columns": [["id": "queue", "title": "待", "limit": TaskBoardPolicy.capacity.upperBound + 1], ["id": "doing", "title": "中"], ["id": "waiting", "title": "等"], ["id": "review", "title": "验"]]],
        ]
        for payload in badPayloads { #expect(throws: (any Error).self) { try decodeTemplate(payload) } }

        var broken = TaskBoardState()
        broken.columns[0].followsStatus = [UUID()]
        #expect(throws: (any Error).self) { try TaskBoardColumnTemplate(name: "损坏", state: broken) }
        let valid = try TaskBoardColumnTemplate(name: "正常", state: base)
        #expect(throws: (any Error).self) { try valid.applying(to: broken) }
    }
}
