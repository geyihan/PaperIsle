import Foundation
import Testing
@testable import PaperIsle

struct TaskBoardSelectionTests {
    private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let third = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    private let fourth = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

    private var order: [UUID] { [first, second, third, fourth] }

    @Test func replaceAndToggleKeepSelectionIndependentOfViewState() throws {
        var selection = TaskBoardSelection()
        selection = try selection.applying(second, ordered: order, intent: .replace)
        #expect(selection.ids == [second])
        #expect(selection.anchor == second)

        selection = try selection.applying(fourth, ordered: order, intent: .toggle)
        #expect(selection.ids == [second, fourth])
        #expect(selection.anchor == fourth)

        selection = try selection.applying(second, ordered: order, intent: .toggle)
        #expect(selection.ids == [fourth])
        #expect(selection.anchor == second)
    }

    @Test func extendSelectsInclusiveRangeFromAnchor() throws {
        var selection = TaskBoardSelection()
        selection = try selection.applying(second, ordered: order, intent: .replace)
        selection = try selection.applying(fourth, ordered: order, intent: .extend)
        #expect(selection.ids == [second, third, fourth])
        #expect(selection.anchor == second)

        selection = try selection.applying(first, ordered: order, intent: .extend)
        #expect(selection.ids == [first, second])
        #expect(selection.anchor == second)
    }

    @Test func reconciliationDropsStaleCardsAndAnchor() throws {
        let selection = TaskBoardSelection(ids: [first, third], anchor: third)
        let reconciled = try selection.reconciled(ordered: [first, second])
        #expect(reconciled.ids == [first])
        #expect(reconciled.anchor == nil)
        #expect(reconciled.clearing().isEmpty)
    }

    @Test func invalidOrdersAndUnknownCardsAreRejected() throws {
        #expect(throws: TaskBoardSelection.ValidationError.emptyOrder) {
            try TaskBoardSelection().applying(first, ordered: [], intent: .replace)
        }
        #expect(throws: TaskBoardSelection.ValidationError.duplicateIdentifier(second)) {
            try TaskBoardSelection.validate([first, second, second])
        }
        #expect(throws: TaskBoardSelection.ValidationError.unknownIdentifier(fourth)) {
            try TaskBoardSelection().applying(fourth, ordered: [first, second], intent: .replace)
        }
    }

    @Test func invalidAnchorIsClearedAtConstructionAndExtendFallsBackToClickedCard() throws {
        let selection = TaskBoardSelection(ids: [first], anchor: second)
        #expect(selection.anchor == nil)
        let extended = try selection.applying(third, ordered: order, intent: .extend)
        #expect(extended.ids == [third])
        #expect(extended.anchor == third)
    }
}
