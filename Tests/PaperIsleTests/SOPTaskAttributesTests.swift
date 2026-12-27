import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 实际写入字段")
struct SOPTaskAttributesTests {
    private enum Sample {
        static let group = PlanFacet(id: "team", path: ["团队"])
        static let left = PlanFacet(id: "left", path: ["团队", "核对"])
        static let right = PlanFacet(id: "right", path: ["团队", "跟进"])
        static let privateTag = PlanFacet(id: "private", path: ["个人"])
        static let duplicate = PlanFacet(id: "duplicate", path: ["个人", "核对"])
        static let tags = [group, left, right, privateTag, duplicate]
        static let title = "试验任务"
        static let line = 7
        static let attributes = "@tags(团队 › 核对, 跟进) @planned(2028-02-29) @due(2028-03-01T12:34:56) @estimate(2h) @flagged"
        static let task = "task"
    }

    private func catalog() -> OmniCatalog {
        var result = ActionFixture.catalog([ActionFixture.item(Sample.task)])
        result.tags = Sample.tags
        result.tagMeta = Dictionary(uniqueKeysWithValues: Sample.tags.map {
            ($0.id, .init(status: .active, allowsNextAction: true))
        })
        result.mutuallyExclusiveTagIDs = []
        result.droppedTagIDs = []
        return result
    }

    private func node(_ suffix: String) -> SOPOutline.Node {
        .init(id: .zero, line: Sample.line, parentID: nil, depth: .zero,
              title: Sample.title + " " + suffix, kind: .step)
    }

    private func attributes(_ text: String, in choices: OmniCatalog? = nil,
                            zone: TimeZone = .gmt) throws -> SOPTaskAttributes {
        try SOPTaskAttributes(node(text), catalog: choices ?? catalog(), zone: zone)
    }

    @Test func appliesOnlyAuthorizedFieldsAndPreservesDestination() throws {
        let parsed = try attributes(Sample.attributes)
        try parsed.validate()
        #expect(parsed.title == Sample.title && parsed.tagIDs == [Sample.left.id, Sample.right.id])
        #expect(try SOPTaskAttributes.title(node(Sample.attributes)) == Sample.title)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .gmt
        #expect(parsed.planned == calendar.date(from: DateComponents(year: 2028, month: 2, day: 29)))
        #expect(parsed.due == calendar.date(from: DateComponents(year: 2028, month: 3, day: 1,
                                                                 hour: 12, minute: 34, second: 56)))
        var values = OmniTaskValues(title: "", projectID: "project", parentID: "parent", tagIDs: [],
                                    planned: nil, due: nil, completed: false)
        parsed.apply(to: &values)
        #expect(values.projectID == "project" && values.parentID == "parent")
        #expect(values.estimatedMinutes == 2 * PlanClock.minutesPerHour && values.flagged == true)
        values.tagIDs.reverse()
        #expect(parsed.matches(values))
        values.due = values.due?.addingTimeInterval(0.1)
        #expect(!parsed.matches(values))
        let restored = try JSONDecoder().decode(SOPTaskAttributes.self, from: JSONEncoder().encode(parsed))
        #expect(restored == parsed)
    }

    @Test func plainTitleDoesNotRequireTagMetadataAndFalseFlagIsEquivalentToNil() throws {
        var choices = catalog()
        choices.tagMeta = nil
        let plain = node("交给 tester@example.invalid")
        let parsed = try SOPTaskAttributes(plain, catalog: choices, zone: .gmt)
        #expect(parsed.title == plain.title && parsed.flagged == nil && parsed.tagIDs.isEmpty)
        var values = OmniTaskValues(title: plain.title, projectID: nil, parentID: nil, tagIDs: [],
                                    planned: nil, due: nil, completed: false, flagged: false)
        #expect(parsed.matches(values))
        values.completed = true
        #expect(!parsed.matches(values))
        #expect(throws: Problem.self) { try attributes("@tags(跟进)", in: choices) }
    }

    @Test func ambiguousDisabledAndExclusiveTagsNeverResolveImplicitly() {
        for value in ["@tags(核对)", "@tags(不存在)", "@tags(团队 › 跟进, 跟进)", "@tags(跟进,跟进)"] {
            #expect(throws: Problem.self) { try attributes(value) }
        }
        var choices = catalog()
        choices.mutuallyExclusiveTagIDs = [Sample.group.id]
        #expect(throws: Problem.self) { try attributes(Sample.attributes, in: choices) }
        choices = catalog()
        choices.droppedTagIDs = [Sample.group.id]
        #expect(throws: Problem.self) { try attributes("@tags(跟进)", in: choices) }
        for id in [Sample.group.id, Sample.right.id] {
            choices = catalog()
            choices.tagMeta?[id] = .init(status: .onHold, allowsNextAction: false)
            #expect(throws: Problem.self) { try attributes("@tags(跟进)", in: choices) }
            choices.tagMeta?[id] = nil
            #expect(throws: Problem.self) { try attributes("@tags(跟进)", in: choices) }
        }
    }

    @Test func invalidFieldsIncludeTheLineButNotPrivateInput() {
        for suffix in ["@due(+2d)", "@planned(today)", "@due(2028-02-30)", "@defer(2028-01-01)",
                       "@planned(2028-02-03) @due(2028-02-01)", "@repeat(FREQ=WEEKLY)",
                       "@done", "@flagged @flagged", "@secret(保密值)", "@tags(保密值)", "@estimate(0m)"] {
            do {
                _ = try attributes(suffix)
                Issue.record("禁止下发未验证的属性")
            } catch {
                #expect(error.localizedDescription.contains("第 \(Sample.line) 行"))
                #expect(!error.localizedDescription.contains(Sample.title))
                #expect(!error.localizedDescription.contains("保密值"))
            }
        }
        var blocked = node("原标题")
        blocked.done = true
        #expect(throws: Problem.self) { try SOPTaskAttributes(blocked, catalog: catalog(), zone: .gmt) }
        blocked.done = false
        blocked.skipped = true
        #expect(throws: Problem.self) { try SOPTaskAttributes(blocked, catalog: catalog(), zone: .gmt) }
    }

    @Test func daylightSavingGapsAndAmbiguitiesRejectInsteadOfShifting() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(throws: Problem.self) { try attributes("@planned(2026-03-08 02:30)", zone: zone) }
        #expect(throws: Problem.self) { try attributes("@due(2026-11-01 01:30:15)", zone: zone) }
        let unique = try attributes("@due(2026-03-08 03:30)", zone: zone)
        var utc = PlanPolicy.calendar
        utc.timeZone = .gmt
        #expect(unique.due == utc.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 10, minute: 30)))
    }

    @Test func halfHourFoldAndSkippedCivilDayCannotBeSentAsUniqueDates() throws {
        let island = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        let apia = try #require(TimeZone(identifier: "Pacific/Apia"))
        #expect(throws: Problem.self) { try attributes("@due(2026-04-05 01:45)", zone: island) }
        #expect(throws: Problem.self) { try attributes("@planned(2026-10-04T02:15)", zone: island) }
        #expect(throws: Problem.self) { try attributes("@planned(2011-12-30)", zone: apia) }
        var utc = PlanPolicy.calendar
        utc.timeZone = .gmt
        let firstUnique = try attributes("@planned(2026-04-05T02:00)", zone: island)
        #expect(firstUnique.planned == utc.date(from: DateComponents(year: 2026, month: 4, day: 4,
                                                                    hour: 15, minute: 30)))
    }

    @Test func readbackUsesTheExactRemotePlanAndMetadata() throws {
        let parsed = try attributes(Sample.attributes)
        let tags = [Sample.right, Sample.left]
        var choices = catalog()
        choices.plannedDates?[Sample.task] = parsed.planned
        choices.taskMeta?[Sample.task] = .init(estimatedMinutes: parsed.estimatedMinutes, flagged: true)
        let record = OmniPlanRecord(id: Sample.task, title: Sample.title, project: ActionFixture.facet, tags: tags,
                                    planned: parsed.planned, due: parsed.due, completed: nil, status: .open)
        var item = ActionFixture.item(Sample.task)
        item.title = Sample.title
        item.tags = tags
        item.due = parsed.due
        item.planned = ActionFixture.now
        #expect(parsed.matches(item, catalog: choices) && parsed.matches(record, catalog: choices))
        choices.taskMeta?[Sample.task] = .init(estimatedMinutes: parsed.estimatedMinutes, flagged: false)
        #expect(!parsed.matches(record, catalog: choices))
        choices.taskMeta?[Sample.task] = .init(estimatedMinutes: parsed.estimatedMinutes, flagged: true)
        choices.plannedDates?[Sample.task] = nil
        #expect(!parsed.matches(item, catalog: choices) && !parsed.matches(record, catalog: choices))
        choices.plannedDates?[Sample.task] = parsed.planned
        item.missing = true
        #expect(!parsed.matches(item, catalog: choices))
        choices.taskMeta = nil
        #expect(!parsed.matches(record, catalog: choices))
    }

    @Test func oneFullCatalogSupportsABoundedOutlineWithoutReusingAnEarlierGrant() throws {
        let tags = (0..<OmniCatalog.maxTags).map { PlanFacet(id: "tag\($0)", path: ["标签\($0)"]) }
        let ids = (0..<PlanPolicy.maxRemote).map { "remote\($0)" }
        var directory = OmniCatalog(folders: [], projects: [], taskIDs: ids, parents: [:],
                                    tags: tags, plannedDates: [:], displayOnly: [])
        directory.tagMeta = Dictionary(uniqueKeysWithValues: tags.map {
            ($0.id, .init(status: .active, allowsNextAction: true))
        })
        let last = try #require(tags.last)
        var resolver = SOPTaskAttributes.Resolver(catalog: directory, zone: .gmt)
        for (id, tag) in zip(ids.suffix(SOPOutline.Policy.limit), tags) {
            let attributes = try SOPTaskAttributes(node("@tags(\(last.name), \(tag.name))"), resolver: &resolver)
            #expect(attributes.tagIDs == [last.id, tag.id])
            let task = PlanItem(title: Sample.title, origin: .omniFocus, tags: [tag, last], remoteID: id)
            #expect(attributes.matches(task, resolver: resolver))
        }
        let same = node("@tags(\(last.name))")
        let original = try SOPTaskAttributes(same, resolver: &resolver)
        let repeated = try SOPTaskAttributes(same, resolver: &resolver)
        #expect(original == repeated)
        directory.droppedTagIDs = [last.id]
        directory.tagMeta?[last.id] = .init(status: .dropped, allowsNextAction: false)
        var fresh = SOPTaskAttributes.Resolver(catalog: directory, zone: .gmt)
        #expect(throws: Problem.self) { try SOPTaskAttributes(same, resolver: &fresh) }
    }

    @Test func cachedSelectionStillRequiresUniqueActiveAncestorsAndExclusiveSiblings() throws {
        var choices = catalog()
        var first = SOPTaskAttributes.Resolver(catalog: choices, zone: .gmt)
        let source = node(Sample.attributes)
        let parsed = try SOPTaskAttributes(source, resolver: &first)
        #expect(try SOPTaskAttributes(source, resolver: &first) == parsed)
        #expect(throws: Problem.self) { try SOPTaskAttributes(node("@tags(核对)"), resolver: &first) }
        choices.mutuallyExclusiveTagIDs = [Sample.group.id]
        var second = SOPTaskAttributes.Resolver(catalog: choices, zone: .gmt)
        #expect(throws: Problem.self) { try SOPTaskAttributes(source, resolver: &second) }
        choices.tagMeta?[Sample.group.id] = .init(status: .onHold, allowsNextAction: false)
        var third = SOPTaskAttributes.Resolver(catalog: choices, zone: .gmt)
        #expect(throws: Problem.self) { try SOPTaskAttributes(node("@tags(跟进)"), resolver: &third) }
    }
}
