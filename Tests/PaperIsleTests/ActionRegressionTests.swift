import SwiftUI
import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("主动任务管理集成回归")
struct ActionRegressionTests {
    typealias F = ActionFixture

    @Test func calendarAndIdentity() throws {
        let day = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2028, month: 2, day: 29)))
        let change = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day))
        var values = ActionPreferences.Values()
        var row = F.item("cycle")
        try values.choose(.ignore, item: row, now: day)
        row.reviewID = UUID()
        #expect(!values.ignored.contains(row.reviewIdentity))
        try values.choose(.focus, item: row, now: change)
        #expect(values.ignored.isEmpty && values.focus == [row.reviewIdentity])
        values.ignored = values.focus
        #expect(throws: Problem.self) { try values.validate() }
    }

    @Test func independentProjectsAndThresholds() throws {
        var row = F.item("first")
        row.due = F.now
        var catalog = F.catalog([row])
        catalog.taskMeta?["first"]?.effectiveDeferDate = F.now.addingTimeInterval(1)
        let before = try ActionSnapshot(items: [row], catalog: catalog, now: F.now)
        let after = try ActionSnapshot(items: [row], catalog: catalog, now: F.now.addingTimeInterval(1))
        #expect(before.actions[row.id]?.state == .deferred)
        #expect(after.actions[row.id]?.state == .ready)
        #expect(after.projects["empty"]?.overdue == 0)
        #expect(after.projects[F.facet.id]?.overdue == 1)
        let empty = try DailyRecommendations(snapshot: after, selected: [], values: .init())
        #expect(empty.picks.isEmpty)
        var invalid = ActionRules()
        invalid.count = Int.max
        #expect(throws: Problem.self) { try invalid.validate() }
    }

    @MainActor @Test func localOnlyAndOffscreen() async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let store = model.plans
        let version = store.generation
        let record = F.item("sample")
        for mode in [ColorScheme.light, .dark] {
            await Task.yield()
            autoreleasepool {
                let sheet = ProjectReviewSheet(model: model, store: store, sync: model.omniRefresh, folder: nil)
                let host = NSHostingView(rootView: sheet.environment(\.colorScheme, mode))
                host.setFrameSize(.init(width: ProjectReviewSheet.Layout.width, height: ProjectReviewSheet.Layout.height))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.width == ProjectReviewSheet.Layout.width)
                let form = NSHostingView(rootView: AwaitPanel(model: model, item: record).environment(\.colorScheme, mode))
                form.setFrameSize(.init(width: Desktop.sheetWidth, height: ProjectReviewSheet.Layout.height))
                form.layoutSubtreeIfNeeded()
                #expect(form.fittingSize.width == Desktop.sheetWidth)
            }
        }
        #expect(store.generation == version && !model.omniEnabled)
        #expect(try model.awaitOperation.journal.read().pending == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ActionPreferences.Policy.file).path))
    }

    @MainActor @Test func clearingPendingWorkIsDenied() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let journal = AwaitJournal(home: home)
        let record = AwaitRecord(token: UUID(), source: "source", instance: UUID(), modified: 1_800_000_000_000,
            project: "project", parent: nil, tag: "wait", follow: CompleteAwaitTests.follow,
            titleDigest: AwaitRecord.digest("等待"), documents: [], started: Date())
        try journal.change(nil, to: record)
        let version = store.generation
        #expect(throws: Problem.self) { try store.clearRemote() }
        #expect(store.generation == version)
        #expect(try journal.read().pending == record)
    }
}
