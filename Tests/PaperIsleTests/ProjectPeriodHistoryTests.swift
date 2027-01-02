import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@Suite("ProjectPeriodHistory")
struct ProjectPeriodHistoryTests {
    private func makeHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pph-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func writeArchive(_ data: Data, to home: URL) throws {
        let url = home.appendingPathComponent(GoalArchivePolicy.file)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func makeGoal(cycleID: UUID, title: String) -> GoalItem {
        GoalItem(cycleID: cycleID, title: title, domain: "技术", expectedOutcome: "产出", acceptanceCriteria: "验收", targetWeek: 12,
                 primaryMetric: GoalMetric(name: "项", kind: .count, unit: "个", targetCount: 1, requiresEvidence: true))
    }

    @Test func archiveLifecycleAndCorruption() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = GoalArchive(home: home)
        #expect(try archive.read().isEmpty)
        let cycle = GoalCycle(title: "Q1", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", executionWeeks: 12, reviewWeeks: 1)
        try writeArchive(JSONEncoder().encode(GoalArchiveDocument(cycles: [cycle])), to: home)
        let snap = try archive.read()
        #expect(!snap.isEmpty)
        try archive.check(snap)
        guard let sh = TimeZone(identifier: "Asia/Shanghai"),
              let first = ProjectPeriodHistory.project(document: snap.document, projectID: nil, items: [], targetTimeZone: sh).cycles.first else {
            Issue.record("expected one projected cycle"); return
        }
        #expect(first.startDayKey == "2027-01-04" && first.lastDayKey == "2027-03-28")
        try writeArchive(Data("{".utf8), to: home)
        #expect(throws: (any Error).self) { try archive.check(snap) }
        #expect(throws: (any Error).self) { try archive.read() }
    }

    @Test func globalProjectionOrdersDescendingAndIncludesReviews() throws {
        guard let sh = TimeZone(identifier: "Asia/Shanghai") else { Issue.record("missing TZ"); return }
        let older = GoalCycle(title: "旧", timeZoneID: "Asia/Shanghai", startWeekKey: "2026-07-06", executionWeeks: 12, reviewWeeks: 1)
        let newer = GoalCycle(title: "新", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", executionWeeks: 12, reviewWeeks: 1)
        let goal = makeGoal(cycleID: newer.id, title: "目标甲")
        let review = GoalCycleReviewRecord(cycleID: newer.id, summaryText: " 总结 ", lessonsText: "教训", nextFocusText: " ")
        let result = ProjectPeriodHistory.project(document: GoalArchiveDocument(cycles: [older, newer], goals: [goal], reviews: [review]), projectID: nil, items: [], targetTimeZone: sh)
        #expect(result.cycles.map(\.startDayKey) == ["2027-01-04", "2026-07-06"])
        #expect(result.cycles.first?.goalTitles == ["目标甲"])
        #expect(result.cycles.first?.reviews.first?.summary == "总结")
        #expect(result.cycles.first?.reviews.first?.nextFocus == nil)
        #expect(result.cycles.last?.goalTitles.isEmpty == true)
    }

    @Test func projectIsolationAndValidation() throws {
        guard let sh = TimeZone(identifier: "Asia/Shanghai") else { Issue.record("missing TZ"); return }
        let projA = try PlanFacet.local("项目A"), projB = try PlanFacet.local("项目B")
        let cycle = GoalCycle(title: "Q1", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", executionWeeks: 12, reviewWeeks: 1)
        var direct = makeGoal(cycleID: cycle.id, title: "直连"); direct.linkedProjectIDs = [projA.id]
        let linked = makeGoal(cycleID: cycle.id, title: "链接"), other = makeGoal(cycleID: cycle.id, title: "隔离")
        var itemA = PlanItem(title: "私密标题", project: projA); itemA.remoteID = "r1"
        var missingA = PlanItem(title: "缺失", project: projA); missingA.missing = true
        let itemB = PlanItem(title: "他项", project: projB)
        guard let origin = GoalSourceOrigin(rawValue: itemA.origin.rawValue) else { Issue.record("origin"); return }
        let links = [
            GoalTaskLink(cycleID: cycle.id, goalID: linked.id, taskID: itemA.id, reviewIdentity: itemA.reviewIdentity, origin: origin, remoteID: "r1"),
            GoalTaskLink(cycleID: cycle.id, goalID: other.id, taskID: itemA.id, reviewIdentity: itemA.reviewIdentity, origin: origin, remoteID: "r1", unlinkedAt: Date()),
            GoalTaskLink(cycleID: cycle.id, goalID: other.id, taskID: itemA.id, reviewIdentity: itemA.reviewIdentity, origin: origin, remoteID: "r2"),
            GoalTaskLink(cycleID: cycle.id, goalID: other.id, taskID: missingA.id, reviewIdentity: missingA.reviewIdentity, origin: origin),
            GoalTaskLink(cycleID: cycle.id, goalID: other.id, taskID: itemB.id, reviewIdentity: itemB.reviewIdentity, origin: origin)
        ]
        let review = GoalCycleReviewRecord(cycleID: cycle.id, summaryText: "秘密总结", lessonsText: "秘密教训", nextFocusText: "秘密重点")
        let doc = GoalArchiveDocument(cycles: [cycle], goals: [direct, linked, other], links: links, reviews: [review])
        let scoped = ProjectPeriodHistory.project(document: doc, projectID: projA.id, items: [itemA, missingA, itemB], targetTimeZone: sh)
        #expect(scoped.cycles.first?.goalTitles == ["直连", "链接"])
        #expect(scoped.cycles.first?.reviews.isEmpty == true && scoped.cycles.first?.commitmentCount == 0 && scoped.cycles.first?.settlementCount == 0)
        #expect(ProjectPeriodHistory.project(document: doc, projectID: "", items: [], targetTimeZone: sh).cycles.isEmpty)
        #expect(ProjectPeriodHistory.project(document: doc, projectID: PlanProjection.unassigned, items: [], targetTimeZone: sh).cycles.isEmpty)
        #expect(ProjectPeriodHistory.project(document: doc, projectID: "bad id\n", items: [], targetTimeZone: sh).cycles.isEmpty)
        #expect(ProjectPeriodHistory.project(document: doc, projectID: projA.id, items: Array(repeating: itemA, count: PlanPolicy.maxItems + 1), targetTimeZone: sh).cycles.isEmpty)
    }

    @Test func crossTimeZoneAndDSTNaturalDay() throws {
        guard let sh = TimeZone(identifier: "Asia/Shanghai") else { Issue.record("missing TZ"); return }
        let cycle = GoalCycle(title: "LA", timeZoneID: "America/Los_Angeles", startWeekKey: "2027-01-04", executionWeeks: 12, reviewWeeks: 1)
        guard let entry = ProjectPeriodHistory.project(document: GoalArchiveDocument(cycles: [cycle]), projectID: nil, items: [], targetTimeZone: sh).cycles.first,
              let range = entry.selectionRange else { Issue.record("missing range"); return }
        #expect(entry.startDayKey == "2027-01-04" && entry.lastDayKey == "2027-03-28")
        #expect(GoalCycleCalendar.formatDayKey(range.start, in: sh) == "2027-01-04" && GoalCycleCalendar.formatDayKey(range.lastDay, in: sh) == "2027-03-28")
    }
}
