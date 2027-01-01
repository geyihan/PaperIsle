import Testing
@testable import PaperIsle

struct QuickOpenRankingTests {
    @Test func emptyQueryReturnsZeroScore() throws {
        let query = try QuickOpenQuery("   ")
        #expect(query.score(title: "Alpha", context: "Folder") == .zero)
    }

    @Test func scoresMatchPriorityAndAccumulateAcrossTerms() throws {
        let exact = QuickOpenPolicy.Weight.exact.rawValue
        let prefix = QuickOpenPolicy.Weight.prefix.rawValue
        let contains = QuickOpenPolicy.Weight.contains.rawValue
        let path = QuickOpenPolicy.Weight.path.rawValue

        let single = try QuickOpenQuery("plan")
        #expect(single.score(title: "Plan", context: "Other") == exact)
        #expect(single.score(title: "Plan", context: "Plan") == exact)
        #expect(single.score(title: "Planner", context: "Other") == prefix)
        #expect(single.score(title: "MyPlan", context: "Other") == contains)
        #expect(single.score(title: "Notes", context: "Project Plan") == path)
        #expect(single.score(title: "Notes", context: "Archive") == nil)

        let multi = try QuickOpenQuery("plan road")
        #expect(multi.score(title: "Plan", context: "Roadmap") == exact + path)
        #expect(multi.score(title: "Planning", context: "Offroad") == prefix + path)
        #expect(multi.score(title: "My Plan", context: "Other") == nil)
    }

    @Test func normalizesUnicodeAndCase() throws {
        let exact = QuickOpenPolicy.Weight.exact.rawValue
        let prefix = QuickOpenPolicy.Weight.prefix.rawValue
        let path = QuickOpenPolicy.Weight.path.rawValue

        let decomposedQuery = try QuickOpenQuery("cafe\u{0301}")
        #expect(decomposedQuery.score(title: "CAFÉ", context: "") == exact)
        #expect(decomposedQuery.score(title: "Café Note", context: "") == prefix)

        let composedQuery = try QuickOpenQuery("CAFÉ")
        #expect(composedQuery.score(title: "Notes", context: "Me\u{0301}moire / cafe\u{0301}") == path)
    }

    @Test func rejectsTagAndPathTerms() throws {
        let tag = try QuickOpenQuery("\(QuickOpenPolicy.tagPrefix)work")
        let path = try QuickOpenQuery("project\(QuickOpenPolicy.pathSeparator)weekly")
        let mixedTag = try QuickOpenQuery("note \(QuickOpenPolicy.tagPrefix)work")
        let mixedPath = try QuickOpenQuery("note project\(QuickOpenPolicy.pathSeparator)weekly")

        for query in [tag, path, mixedTag, mixedPath] {
            #expect(query.score(title: "note", context: "project weekly work") == nil)
        }
    }

    @Test func ordersDescendingWithStableInsertionOrder() {
        var ranking = QuickOpenRanking<String>()
        ranking.offer("low-1", score: QuickOpenPolicy.Weight.path.rawValue)
        ranking.offer("mid-1", score: QuickOpenPolicy.Weight.contains.rawValue)
        ranking.offer("high-1", score: QuickOpenPolicy.Weight.exact.rawValue)
        ranking.offer("mid-2", score: QuickOpenPolicy.Weight.contains.rawValue)
        ranking.offer("high-2", score: QuickOpenPolicy.Weight.exact.rawValue)
        ranking.offer("mid-3", score: QuickOpenPolicy.Weight.contains.rawValue)

        #expect(ranking.total == 6)
        #expect(ranking.rows == ["high-1", "high-2", "mid-1", "mid-2", "mid-3", "low-1"])
    }

    @Test func enforcesRowLimitAndSkipsConstructionForLowOrTiedTail() {
        let limit = QuickOpenPolicy.rowLimit
        let baseScore = QuickOpenPolicy.Weight.contains.rawValue
        let highScore = QuickOpenPolicy.Weight.exact.rawValue
        var built: [String] = []
        var ranking = QuickOpenRanking<String>()

        func make(_ label: String) -> String {
            built.append(label)
            return label
        }

        for index in 0..<limit {
            ranking.offer(make("base-\(index)"), score: baseScore)
        }

        ranking.offer(make("lower"), score: baseScore - 1)
        ranking.offer(make("tied"), score: baseScore)
        ranking.offer(make("winner"), score: highScore)
        ranking.offer(make("tie-after-winner"), score: baseScore)

        #expect(ranking.total == limit + 4)
        #expect(ranking.rows.count == limit)
        #expect(ranking.rows.first == "winner")
        #expect(ranking.rows.last == "base-\(limit - 2)")
        #expect(!built.contains("lower"))
        #expect(!built.contains("tied"))
        #expect(!built.contains("tie-after-winner"))
        #expect(built.contains("winner"))
        #expect(built.count == limit + 1)
    }

    @Test func clampsNegativeOmittedAndPreventsOverflow() {
        var negative = QuickOpenRanking<String>(omitted: -5)
        #expect(negative.total == .zero)
        negative.offer("item", score: QuickOpenPolicy.Weight.path.rawValue)
        #expect(negative.total == 1)

        var saturated = QuickOpenRanking<String>(omitted: .max)
        #expect(saturated.total == .max)
        saturated.offer("item", score: QuickOpenPolicy.Weight.exact.rawValue)
        #expect(saturated.total == .max)
        #expect(saturated.rows == ["item"])

        var omitted = QuickOpenRanking<String>(omitted: 3)
        omitted.offer("item", score: QuickOpenPolicy.Weight.contains.rawValue)
        #expect(omitted.total == 4)
        #expect(omitted.rows == ["item"])
    }

    @Test func handlesNegativeAndExtremeScoresWithoutOverflow() {
        var ranking = QuickOpenRanking<String>()
        ranking.offer("min", score: .min)
        ranking.offer("negative", score: -1)
        ranking.offer("zero", score: .zero)
        ranking.offer("max", score: .max)

        #expect(ranking.total == 4)
        #expect(ranking.rows == ["max", "zero", "negative", "min"])
    }
}
