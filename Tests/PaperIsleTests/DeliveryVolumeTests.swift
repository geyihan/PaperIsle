import Foundation
import Testing
@testable import PaperIsle

struct DeliveryVolumeTests {
    private enum Sample {
        static let startIndex = 0
        static let titlePrefix = "Task "
        static let estimatedMinutes = 60
        static let actualMinutes = 30
    }

    @Test func volume() throws {
        let now = Date.now
        let count = PlanPolicy.maxRemote
        let rows = (Sample.startIndex..<count).map { index in
            PlanItem(
                title: "\(Sample.titlePrefix)\(index)",
                status: .done,
                completed: now,
                estimatedMinutes: Sample.estimatedMinutes,
                actualMinutes: Sample.actualMinutes
            )
        }

        let totals = try DeliveryTotals(items: rows, now: now)
        #expect(totals.count == count)
        #expect(totals.completed == count)
        #expect(totals.actualCount == count)
        #expect(totals.actualMinutes == count * Sample.actualMinutes)
        #expect(totals.estimatedMinutes == count * Sample.estimatedMinutes)

        let duplicated = rows + rows
        #expect(duplicated.count <= PlanPolicy.maxItems)
        let deduplicated = try DeliveryTotals(items: duplicated, now: now)
        #expect(deduplicated == totals)
    }
}
