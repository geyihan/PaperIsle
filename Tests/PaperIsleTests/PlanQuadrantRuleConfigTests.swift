import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限规则配置契约")
struct PlanQuadrantRuleConfigTests {
    @Test func newConfigsDefaultToTodayAndLegacyMissingHorizonStaysAllActive() throws {
        var newSetup = PlanQuadrantConfig()
        newSetup.horizon = PlanQuadrantConfig.newSetupHorizon
        #expect(newSetup.horizon == .today)
        let legacy = try JSONDecoder().decode(PlanQuadrantConfig.self, from: Data("{}".utf8))
        #expect(legacy.horizon == .allActive)

        let explicit = try JSONDecoder().decode(PlanQuadrantConfig.self,
            from: Data(#"{"horizon":"无日期"}"#.utf8))
        #expect(explicit.horizon == .noDate)
    }

    @Test func legacyArchiveDefaultsToTagClassification() throws {
        var archive = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(PlanQuadrantConfig(parentTagID: "parent", tagIDs: [.q1: "one"]))
        ) as? [String: Any])
        archive.removeValue(forKey: "classification")
        let decoded = try JSONDecoder().decode(PlanQuadrantConfig.self,
            from: JSONSerialization.data(withJSONObject: archive))
        #expect(decoded.classification.mode == .tags)
        #expect(decoded.classification.importantTagIDs.isEmpty)
        #expect(decoded.classification.urgentWithinDays == PlanQuadrantRuleConfig.defaultUrgentWithinDays)
    }

    @Test func ruleConfigurationRoundTripsAndValidates() throws {
        let config = PlanQuadrantConfig(
            parentTagID: "parent",
            tagIDs: [.q1: "one", .q2: "two", .q3: "three", .q4: "four"],
            horizon: .nextSevenDays,
            classification: .init(mode: .deadline, importantTagIDs: ["important"], urgentWithinDays: 3))
        try config.validate()
        let restored = try JSONDecoder().decode(PlanQuadrantConfig.self, from: JSONEncoder().encode(config))
        #expect(restored == config)
        #expect(restored.classification.hint.contains("截止日"))
    }

    @Test func tagModeCannotCarryNonTagRuleFields() {
        let config = PlanQuadrantConfig(classification: .init(mode: .tags, importantTagIDs: ["important"]))
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func invalidWindowAndFacetIDsAreRejected() {
        let invalidWindow = PlanQuadrantConfig(classification: .init(mode: .deadline,
                                                                       importantTagIDs: [],
                                                                       urgentWithinDays: 0))
        #expect(throws: (any Error).self) { try invalidWindow.validate() }

        let invalidID = PlanQuadrantConfig(classification: .init(mode: .deadline,
                                                                  importantTagIDs: ["bad id"],
                                                                  urgentWithinDays: 1))
        #expect(throws: (any Error).self) { try invalidID.validate() }
    }

    @Test func deadlineModeProjectsImportanceAndUrgencyWithoutWritingTags() throws {
        let important = PlanFacet(id: "important", path: ["重要"])
        let today = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 12, day: 27)))
        let soon = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: today))
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 5, to: today))
        let config = PlanQuadrantConfig(classification: .init(mode: .deadline,
            importantTagIDs: [important.id], urgentWithinDays: 2))
        let importantSoon = PlanItem(title: "重要且紧急", due: soon, tags: [important])
        let importantLater = PlanItem(title: "重要不紧急", due: later, tags: [important])
        let plainSoon = PlanItem(title: "紧急不重要", due: soon)
        let plainLater = PlanItem(title: "不重要不紧急")
        let projection = try PlanQuadrantProjection.build(items: [importantSoon, importantLater, plainSoon, plainLater],
            preferences: .init(), filter: .init(), catalog: nil, config: config, today: today, omniEnabled: false)
        #expect((projection.buckets[.q1] ?? []).map { $0.item.id } == [importantSoon.id])
        #expect((projection.buckets[.q2] ?? []).map { $0.item.id } == [importantLater.id])
        #expect((projection.buckets[.q3] ?? []).map { $0.item.id } == [plainSoon.id])
        #expect((projection.buckets[.q4] ?? []).map { $0.item.id } == [plainLater.id])
        #expect(projection.unassigned.isEmpty)
        #expect(importantSoon.tags == [important])
    }

    @Test("规则分类使用父链有效截止日的最早日期")
    func deadlineModeUsesInheritedEffectiveDue() throws {
        let today = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 12, day: 27)))
        let early = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: today))
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 5, to: today))
        let earlyParent = PlanItem(title: "早截止父任务", due: early)
        let lateChild = PlanItem(title: "子任务自有截止日晚于父任务", due: later, localParentID: earlyParent.id)
        let lateParent = PlanItem(title: "晚截止父任务", due: later)
        let inheritedChild = PlanItem(title: "继承父任务截止日", localParentID: lateParent.id)
        let config = PlanQuadrantConfig(classification: .init(mode: .deadline,
            importantTagIDs: [], urgentWithinDays: 2))
        let projection = try PlanQuadrantProjection.build(
            items: [earlyParent, lateChild, lateParent, inheritedChild], preferences: .init(), filter: .init(),
            catalog: nil, config: config, today: today, omniEnabled: false)

        #expect((projection.buckets[.q3] ?? []).map { $0.item.id } == [earlyParent.id, lateChild.id])
        #expect((projection.buckets[.q4] ?? []).map { $0.item.id } == [lateParent.id, inheritedChild.id])
    }

    @Test("紧急截止窗口右边界不计入窗口")
    func urgentWindowUsesHalfOpenBoundary() throws {
        let important = PlanFacet(id: "important", path: ["重要"])
        let today = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 12, day: 27)))
        let boundary = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 3, to: today))
        let item = PlanItem(title: "边界任务", tags: [important])
        let rules = PlanQuadrantRuleConfig(mode: .deadline, importantTagIDs: [important.id], urgentWithinDays: 2)

        #expect(rules.classify(item: item, catalog: nil, today: today, effectiveDue: boundary) == .q2)
    }
}
