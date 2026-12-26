import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ProjectHealthTests {
    typealias F = ActionFixture

    @Test func thresholds() throws {
        let catalog = F.catalog([])
        let current = try ActionSnapshot(items: [], catalog: catalog, now: F.now)
        let project = try #require(current.projects[F.facet.id])
        #expect(current.health(project) == [.noNext])
        let unknown = try #require(current.projects["empty"])
        #expect(current.health(unknown) == [.noNext, .insufficient])
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: ActionRules.Limits.stalled, to: F.now))
        let overdue = try ActionSnapshot(items: [], catalog: catalog, now: later)
        #expect(overdue.health(project) == [.noNext, .stalled])
        var p = project.project
        p.status = .onHold
        #expect(overdue.health(.init(project: p)).isEmpty)
    }

    @Test func waitingIdentity() throws {
        var row = F.item("letter")
        row.tags = [F.wait]
        var rules = ActionRules()
        rules.waitingTag = F.wait.id
        let result = try ActionSnapshot(items: [row], catalog: F.catalog([row]), rules: rules, now: F.now)
        let project = try #require(result.projects[F.facet.id])
        #expect(result.health(project) == [.waiting])
        #expect(result.followUps(allowed: []).isEmpty)
        #expect(result.followUps(allowed: [project.id]).map(\.id) == [row.id])
    }

    @MainActor @Test func preferencesCAS() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let a = ActionPreferences(home: home), b = ActionPreferences(home: home)
        var changed = a.values
        changed.rules.waitingTag = "invalid/"
        #expect(throws: Problem.self) { try a.save(changed) }
        changed.rules.waitingTag = F.wait.id
        try a.save(changed)
        #expect(throws: (any Error).self) { try b.save(.init()) }
        #expect(ActionPreferences(home: home).values == changed)
        let url = home.appending(path: ActionPreferences.Policy.file)
        let bad = Data("invalid".utf8)
        try bad.write(to: url)
        let broken = ActionPreferences(home: home)
        #expect(broken.problem != nil)
        #expect(throws: Problem.self) { try broken.save(.init()) }
        #expect(try Data(contentsOf: url) == bad)
    }
}
