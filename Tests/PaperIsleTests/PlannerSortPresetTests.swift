import Foundation
import Testing
@testable import PaperIsle

@Suite
struct PlannerSortPresetTests {
    private struct Item: Sendable {
        let id: String
        let key: TaskBoardSortPreset.Key

        init(
            _ id: String,
            title: String = "Item",
            planned: Date? = nil,
            deadline: Date? = nil,
            estimate: Int? = nil,
            project: String? = nil
        ) {
            self.id = id
            self.key = TaskBoardSortPreset.Key(
                title: title,
                planned: planned,
                deadline: deadline,
                estimate: estimate,
                project: project
            )
        }
    }

    private static let baseDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
    private static let earlierDate = baseDate.addingTimeInterval(3_600)
    private static let laterDate = baseDate.addingTimeInterval(7_200)
    private static let nanDate = Date(timeIntervalSinceReferenceDate: .nan)
    private static let positiveInfinityDate = Date(timeIntervalSinceReferenceDate: .infinity)
    private static let negativeInfinityDate = Date(timeIntervalSinceReferenceDate: -.infinity)

    private static let expectedRawValues: [(TaskBoardSortPreset, String)] = [
        (.manual, "手动"),
        (.title, "标题"),
        (.estimate, "估时"),
        (.planned, "排期"),
        (.deadline, "截止日"),
        (.project, "项目"),
        (.longest, "长任务优先"),
    ]
    private static let invalidRawValues = ["", " ", "unknown", "最长优先", "最短优先", " 标题 "]

    private static func orderedIDs(
        _ preset: TaskBoardSortPreset,
        _ items: [Item]
    ) -> [String] {
        preset.ordered(items) { $0.key }.map { $0.id }
    }

    @Test("Preserves raw values and falls back to manual for invalid strings")
    func resolveRawValuesAndFallback() {
        #expect(TaskBoardSortPreset.allCases == Self.expectedRawValues.map { $0.0 })
        for (preset, raw) in Self.expectedRawValues {
            #expect(preset.rawValue == raw)
            #expect(preset.id == preset)
            #expect(TaskBoardSortPreset.resolve(raw) == preset)
        }
        for raw in Self.invalidRawValues {
            #expect(TaskBoardSortPreset.resolve(raw) == .manual)
        }
    }

    @Test("Manual preset preserves input order without evaluating keys")
    func manualPreservesOrderAndSkipsKey() {
        let items = [
            Item("second", title: "Task 10", estimate: 60),
            Item("first", title: "Task 2", estimate: 10),
            Item("third", title: "Task 1", estimate: 30),
        ]
        var keyCalls = 0
        let result = TaskBoardSortPreset.manual.ordered(items) { item in
            keyCalls += 1
            return item.key
        }
        #expect(result.map { $0.id } == ["second", "first", "third"])
        #expect(keyCalls == 0)
    }

    @Test("Non-manual presets evaluate key once per element")
    func nonManualPresetsEvaluateKeyOncePerElement() {
        let items = [
            Item("a", title: "B", planned: Self.laterDate, deadline: Self.earlierDate, estimate: 20, project: "P2"),
            Item("b", title: "A", planned: Self.earlierDate, deadline: Self.laterDate, estimate: 10, project: "P1"),
        ]
        let single = [items[0]]
        for preset in TaskBoardSortPreset.allCases where preset != .manual {
            var calls = 0
            _ = preset.ordered(items) { item in
                calls += 1
                return item.key
            }
            #expect(calls == items.count)

            var singleCalls = 0
            _ = preset.ordered(single) { item in
                singleCalls += 1
                return item.key
            }
            #expect(singleCalls == 1)

            var emptyCalls = 0
            _ = preset.ordered([Item]()) { item in
                emptyCalls += 1
                return item.key
            }
            #expect(emptyCalls == 0)
        }
    }

    @Test("Title uses localized natural order and keeps equal titles stable")
    func titleNaturalOrderAndStability() {
        let items = [
            Item("t10", title: "Task 10"),
            Item("t2-first", title: "Task 2"),
            Item("t1", title: "Task 1"),
            Item("t2-second", title: "Task 2"),
        ]
        #expect(Self.orderedIDs(.title, items) == ["t1", "t2-first", "t2-second", "t10"])
    }

    @Test("Planned and deadline sort ascending with nil and non-finite dates last")
    func datePresetsSortAscendingWithInvalidDatesLast() {
        let plannedItems = [
            Item("nil-b", title: "Item 10", planned: nil),
            Item("later", title: "Z", planned: Self.laterDate),
            Item("pos-inf", title: "Item 2", planned: Self.positiveInfinityDate),
            Item("early", title: "Y", planned: Self.earlierDate),
            Item("neg-inf", title: "Item 2", planned: Self.negativeInfinityDate),
            Item("nan", title: "Item 1", planned: Self.nanDate),
            Item("base", title: "X", planned: Self.baseDate),
        ]
        #expect(
            Self.orderedIDs(.planned, plannedItems) == [
                "base", "early", "later", "nan", "pos-inf", "neg-inf", "nil-b",
            ]
        )

        let deadlineItems = [
            Item("nil", title: "C", planned: Self.baseDate, deadline: nil),
            Item("late", title: "B", planned: Self.baseDate, deadline: Self.laterDate),
            Item("nan", title: "A", planned: Self.laterDate, deadline: Self.nanDate),
            Item("early", title: "D", planned: Self.laterDate, deadline: Self.earlierDate),
        ]
        #expect(Self.orderedIDs(.deadline, deadlineItems) == ["early", "late", "nan", "nil"])
    }

    @Test("Equal finite dates break ties by title natural order then original position")
    func equalFiniteDatesTieBreak() {
        let items = [
            Item("t10", title: "Item 10", planned: Self.baseDate, deadline: Self.baseDate),
            Item("t2-first", title: "Item 2", planned: Self.baseDate, deadline: Self.baseDate),
            Item("t2-second", title: "Item 2", planned: Self.baseDate, deadline: Self.baseDate),
        ]
        #expect(Self.orderedIDs(.planned, items) == ["t2-first", "t2-second", "t10"])
        #expect(Self.orderedIDs(.deadline, items) == ["t2-first", "t2-second", "t10"])
    }

    @Test("Estimate and longest place non-positive and nil values last")
    func estimateAndLongestPlaceNonPositiveAndNilLast() {
        let items = [
            Item("zero", title: "Item 2", estimate: 0),
            Item("sixty", title: "Z", estimate: 60),
            Item("nil-1", title: "Item 1", estimate: nil),
            Item("neg", title: "Item 2", estimate: -15),
            Item("ten", title: "Y", estimate: 10),
            Item("thirty-a", title: "Same", estimate: 30),
            Item("thirty-b", title: "Same", estimate: 30),
            Item("nil-10", title: "Item 10", estimate: nil),
        ]
        #expect(
            Self.orderedIDs(.estimate, items) == [
                "ten", "thirty-a", "thirty-b", "sixty", "nil-1", "zero", "neg", "nil-10",
            ]
        )
        #expect(
            Self.orderedIDs(.longest, items) == [
                "sixty", "thirty-a", "thirty-b", "ten", "nil-1", "zero", "neg", "nil-10",
            ]
        )
    }

    @Test("Project uses localized natural order with blank and nil values last")
    func projectNaturalOrderAndEmptyLast() {
        let items = [
            Item("ws", title: "Item 2", project: " \t\n "),
            Item("p10", title: "Z", project: "Project 10"),
            Item("nil", title: "Item 1", project: nil),
            Item("alpha-trimmed", title: "Task 10", project: "  Alpha  "),
            Item("empty", title: "Item 2", project: ""),
            Item("p2", title: "Y", project: "Project 2"),
            Item("alpha-a", title: "Task 2", project: "Alpha"),
            Item("alpha-b", title: "Task 2", project: "Alpha"),
        ]
        #expect(
            Self.orderedIDs(.project, items) == [
                "alpha-a", "alpha-b", "alpha-trimmed", "p2", "p10", "nil", "ws", "empty",
            ]
        )
    }
}
