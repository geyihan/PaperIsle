import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
struct GoalOutlineWeekDistributionTests {
    private func parseRows(_ text: String) throws -> [GoalOutlinePreviewRow] {
        try GoalOutlineParser.parse(
            text: text,
            documentKey: GoalDocumentRef(library: UUID(), document: UUID()),
            documentModified: Date.now,
            goalID: UUID(),
            goalVersion: 1,
            workScopeSignature: "test"
        ).rows
    }

    @Test func remainderPrefersEarlierWeeks() throws {
        var rows = try parseRows("- A\n- B\n- C\n- D\n- E")
        for index in rows.indices {
            rows[index].selected = true
            rows[index].candidateWeekIndex = nil
        }

        let result = GoalOutlineWeekDistribution.distribute(rows, currentWeekIndex: 2, executionWeeks: 4)
        let expectedWeeks: [Int?] = [2, 2, 3, 3, 4]
        #expect(result.map(\.candidateWeekIndex) == expectedWeeks)
        for index in rows.indices {
            var expected = rows[index]
            expected.candidateWeekIndex = expectedWeeks[index]
            #expect(result[index] == expected)
        }
    }

    @Test func fewerItemsThanRemainingWeeksUsesEarliestWeeks() throws {
        var rows = try parseRows("- A\n- B")
        for index in rows.indices {
            rows[index].selected = true
            rows[index].candidateWeekIndex = nil
        }

        let result = GoalOutlineWeekDistribution.distribute(rows, currentWeekIndex: 1, executionWeeks: 4)
        let expectedWeeks: [Int?] = [1, 2]
        #expect(result.map(\.candidateWeekIndex) == expectedWeeks)
        for index in rows.indices {
            var expected = rows[index]
            expected.candidateWeekIndex = expectedWeeks[index]
            #expect(result[index] == expected)
        }
    }

    @Test func skipsUnselectedAndPreservesTheirWeek() throws {
        var rows = try parseRows("- A\n- B\n- C\n- D")
        for index in rows.indices {
            rows[index].selected = index != 1
            rows[index].candidateWeekIndex = index == 1 ? 4 : nil
        }

        let result = GoalOutlineWeekDistribution.distribute(rows, currentWeekIndex: 2, executionWeeks: 4)
        let expectedWeeks: [Int?] = [2, 4, 3, 4]
        #expect(result.map(\.candidateWeekIndex) == expectedWeeks)
        #expect(result[1] == rows[1])
        for index in [0, 2, 3] {
            var expected = rows[index]
            expected.candidateWeekIndex = expectedWeeks[index]
            #expect(result[index] == expected)
        }
    }

    @Test func invalidWeekParametersLeaveRowsUnchanged() throws {
        var rows = try parseRows("- A\n- B")
        rows[0].selected = true
        rows[0].candidateWeekIndex = 3
        rows[1].selected = true
        rows[1].candidateWeekIndex = 4

        #expect(
            GoalOutlineWeekDistribution.distribute(
                rows,
                currentWeekIndex: 1,
                executionWeeks: GoalCyclePolicy.executionWeeksRange.lowerBound - 1
            ) == rows
        )
        #expect(
            GoalOutlineWeekDistribution.distribute(
                rows,
                currentWeekIndex: 1,
                executionWeeks: GoalCyclePolicy.executionWeeksRange.upperBound + 1
            ) == rows
        )
        #expect(GoalOutlineWeekDistribution.distribute(rows, currentWeekIndex: 0, executionWeeks: 4) == rows)
        #expect(GoalOutlineWeekDistribution.distribute(rows, currentWeekIndex: 5, executionWeeks: 4) == rows)
    }

    @Test func rowCountAbovePolicyLimitLeavesRowsUnchanged() throws {
        var sample = try parseRows("- A\n- B")
        sample[0].selected = true
        sample[0].candidateWeekIndex = 2
        let overLimit = Array(repeating: sample[0], count: GoalCyclePolicy.maxOutlineItems + 1)

        #expect(GoalOutlineWeekDistribution.distribute(overLimit, currentWeekIndex: 1, executionWeeks: 4) == overLimit)
    }
}
