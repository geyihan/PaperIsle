import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 单次同步变化")
struct OmniSyncChangesTests {
    private typealias Changes = OmniSyncChanges
    private enum Fixture {
        static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let hour: TimeInterval = 3_600
        static let title = "交付验收", edited = "新任务", privateText = "只存在于纸屿的备注"
        static let root = "root", child = "subtask", source = "cycle", history = "cycle.0"
        static let missing = "offline", other = "another"
        static let project = PlanFacet(id: "old", path: ["客户", "北区", "交付阶段"])
        static let replacement = PlanFacet(id: "new", path: ["客户", "南区", "交付阶段"])
        static let one = PlanFacet(id: "one", path: ["调试"])
        static let two = PlanFacet(id: "two", path: ["文档"])
    }

    private func task(_ id: String, status: PlanStatus = .todo, missing: Bool = false) -> PlanItem {
        PlanItem(title: Fixture.title, origin: .omniFocus, status: status, remoteID: id, missing: missing)
    }

    private func catalog(date: Date? = nil, child: Bool = false, revision: Int64? = nil,
                         rule: OmniRepeatRule? = nil) -> OmniCatalog {
        let parent = OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)
        let state = OmniCatalog.CompletionState(repeating: rule != nil, past: false, modified: revision, recurrence: rule)
        return OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.root, Fixture.child],
                           parents: child ? [Fixture.child: Fixture.root] : [:], tags: [],
                           plannedDates: date.map { [Fixture.child: $0] } ?? [:], displayOnly: [],
                           completionStates: [Fixture.root: parent, Fixture.child: state])
    }

    private func compare(_ old: [PlanItem], _ new: [PlanItem], before: OmniCatalog? = nil,
                         after: OmniCatalog? = nil, baseline: Bool = false) throws -> Changes {
        try Changes.make(before: old, beforeCatalog: before, after: new, afterCatalog: after,
                         firstRead: baseline, at: Fixture.start)
    }

    @Test func baselineIsDistinctFromUnchangedOrPreviouslyEmpty() throws {
        let local = PlanItem(title: Fixture.privateText)
        let tasks = [local, task(Fixture.root), task(Fixture.child, missing: true)]
        let first = try compare([], tasks, baseline: true)
        #expect(first.firstRead && first.rows.isEmpty && first.taskCount == 1)
        #expect(first.at == Fixture.start)
        let same = try compare(tasks, tasks)
        #expect(!same.firstRead && same.rows.isEmpty && same.taskCount == 1)
        let fromEmpty = try compare([local], tasks)
        #expect(fromEmpty.rows.map(\.id) == [Fixture.root] && fromEmpty.count(.added) == 1)
    }

    @Test("清理后同步详情按双重标识过滤最近失联项，撤销恢复原批次")
    func removingAndRestoringMirrors() throws {
        let old = [task(Fixture.root), task(Fixture.other)]
        var missing = old
        for index in missing.indices { missing[index].missing = true }
        let batch = try compare(old, missing + [task(Fixture.child)])
        let current = try Changes.missing(in: missing)
        let reduced = try batch.retainingMissing(Changes.missing(in: [missing[1]]))
        #expect(reduced.count(.missing) == 1 && reduced.count(nil) == 2)
        #expect(try reduced.search(Fixture.title, kind: .missing).map(\.id) == [Fixture.other])
        #expect(reduced.count(.added) == 1 && reduced.taskCount == batch.taskCount)
        var reused = missing[1]
        reused.remoteID = Fixture.missing
        let replaced = try Changes.missing(in: [reused, task(Fixture.root, missing: true)])
        #expect(try batch.retainingMissing(replaced).rows.map(\.id) == [Fixture.child])
        #expect(try batch.retainingMissing(current).rows == batch.rows)
        #expect(throws: Problem.self) { try batch.retainingMissing(current + current) }
        #expect(throws: Problem.self) { try batch.retainingMissing(batch.rows) }
    }

    @Test func statusAndAvailabilityTakePrecedenceOverConcurrentEdits() throws {
        let old = [task("finish"), task("resume", status: .done), task("cancel"), task("edit"),
                   task("absent"), task("restore", missing: true), task("uncancel", status: .cancelled)]
        var new = old
        new[0].status = .done
        new[0].completed = Fixture.start
        new[1].status = .todo
        new[2].status = .cancelled
        new[3].due = Fixture.start
        new[4].missing = true
        new[5].missing = false
        new[5].status = .done
        new[6].status = .todo
        for position in new.indices where !new[position].missing { new[position].title = Fixture.edited }
        new.append(task("add"))
        let batch = try compare(old, new)
        #expect(batch.rows.map(\.kind) == [.completed, .reopened, .cancelled, .modified, .missing, .restored, .reopened, .added])
        #expect(batch.rows.map(\.itemID) == new.map(\.id))
        #expect(batch.rows[0].fields == [.status, .completed, .title])
        #expect(batch.rows[0].transitions.count == 2)
        let restored = try #require(batch.rows.first { $0.kind == .restored })
        #expect(restored.details.contains { $0.contains(PlanStatus.todo.label) && $0.contains(PlanStatus.done.label) })
        #expect(batch.count(nil) == new.count && batch.count(.reopened) == 2)
        #expect(Changes.Kind.allCases.reduce(0) { $0 + batch.count($1) } == batch.rows.count)
        #expect(batch.taskCount == new.count - 1)
    }

    @Test func localEditsRevisionAndSourceOrderingAreIgnored() throws {
        let parent = task(Fixture.root)
        var old = task(Fixture.child)
        old.tags = [Fixture.one, Fixture.two]
        var edited = old
        edited.note = Fixture.privateText
        edited.key = EntryKey(library: UUID(), document: UUID())
        edited.libraryName = Fixture.privateText
        edited.extra = true
        edited.planned = Fixture.start
        edited.original = Fixture.start
        edited.tags.reverse()
        let noLocal = try compare([old], [edited])
        #expect(noLocal.rows.isEmpty)
        edited.tags = []
        old.tags = []
        let unchanged = try compare([parent, old], [edited, parent], before: catalog(), after: catalog(revision: 1))
        #expect(unchanged.rows.isEmpty)
    }

    @Test func exactTimeAndLegacyDayAreComparedOnlyAtSharedPrecision() throws {
        let parent = task(Fixture.root), instant = Fixture.start
        let early = PlanPolicy.calendar.startOfDay(for: instant)
        let later = early.addingTimeInterval(Fixture.hour)
        var child = task(Fixture.child)
        child.remotePlan = early
        var current = child
        current.planned = later
        let old = [parent, child], new = [parent, current]
        let detailed = try compare(old, new, before: catalog(date: early), after: catalog(date: later))
        let row = try #require(detailed.rows.first)
        #expect(row.fields == [.planned] && row.kind == .modified)
        #expect(row.detail.contains("→") && row.detail.contains(Changes.Field.planned.label))
        let upgraded = try compare(old, new, before: nil, after: catalog(date: later))
        #expect(upgraded.rows.isEmpty)
        current.remotePlan = nil
        current.due = later
        let cleared = try compare([child], [current])
        #expect(cleared.rows.first?.fields == [.planned, .due])
        #expect(cleared.rows.first?.details.count == 2)
    }

    @Test func externalTaskHierarchyTagsAndRepetitionRulesAreTracked() throws {
        let rows = [task(Fixture.root), task(Fixture.child)]
        let daily = OmniRepeatRule(), weekly = OmniRepeatRule(frequency: .weekly)
        let batch = try compare(rows, rows, before: catalog(rule: daily), after: catalog(child: true, rule: weekly))
        #expect(batch.rows.count == 1 && batch.rows.first?.fields == [.parent, .recurrence])
        let upgraded = try compare(rows, rows, before: nil, after: catalog(child: true, rule: weekly))
        #expect(upgraded.rows.isEmpty)
        var child = rows[1]
        child.tags = [Fixture.one]
        #expect(try compare(rows, [rows[0], child]).rows.first?.fields == [.tags])
    }

    @Test func completedOccurrenceAndActiveSourceKeepSeparateIdentifiers() throws {
        let source = task(Fixture.source)
        var moved = source
        moved.remotePlan = Fixture.start
        var history = task(Fixture.history, status: .done)
        history.completed = Fixture.start
        history.reviewID = source.id
        let current = [moved, history]
        let batch = try compare([source], current)
        #expect(batch.rows.map(\.id) == [Fixture.source, Fixture.history])
        #expect(batch.rows.map(\.kind) == [.modified, .completed])
        #expect(batch.rows.last?.itemID == history.id)
        #expect(try compare(current, current).rows.isEmpty)
    }

    @Test func unresolvedListSurvivesNoChangeAndRestoration() throws {
        let old = [task(Fixture.missing, missing: true), task(Fixture.root)]
        let local = PlanItem(title: Fixture.privateText)
        var new = old
        new[1].missing = true
        let batch = try compare(old, new)
        #expect(batch.rows.map(\.id) == [Fixture.root] && batch.rows.first?.kind == .missing)
        #expect(try compare(old, []).rows.map(\.id) == [Fixture.root])
        #expect(try compare(new, new).rows.isEmpty)
        let missing = try Changes.missing(in: new + [local])
        #expect(missing.map(\.id) == [Fixture.missing, Fixture.root])
        #expect(try Changes.search(Fixture.title, in: missing) == missing)
        #expect(try Changes.missing(in: old).map(\.id) == [Fixture.missing])
        #expect(try compare(new, old).rows.first?.kind == .restored)
    }

    @Test func searchCoversBothTitlesAndFullPathsAndExcludesLocalSourceText() throws {
        var old = task(Fixture.root)
        old.project = Fixture.project
        var new = old
        new.title = Fixture.edited
        new.project = Fixture.replacement
        new.note = Fixture.privateText
        let batch = try compare([old], [new, task(Fixture.other)])
        let changed = try #require(batch.rows.first)
        #expect(changed.previousTitle == old.title && changed.previousProject == old.project?.fullName)
        #expect(changed.fields == [.title, .project])
        #expect(changed.transitions.isEmpty)
        for term in [old.title, new.title, "北区", " 南区 ", Fixture.project.fullName] {
            #expect(try batch.search(term, kind: .modified) == [changed])
        }
        #expect(try batch.search(Fixture.edited, kind: .added).isEmpty)
        #expect(try batch.search(Fixture.privateText).isEmpty)
        #expect(!String(reflecting: changed).contains(Fixture.privateText))
        #expect(try batch.search("  ") == batch.rows)
        for bad in ["line\nbreak", String(repeating: "词", count: PlannerLayout.filterLimit + 1)] {
            #expect(throws: Problem.self) { try batch.search(bad) }
        }
    }

    @Test func invalidIdentifiersOversizeAndCancellationNeverEmitPartialChanges() async throws {
        let row = task(Fixture.root)
        var collision = row
        collision.remoteID = Fixture.child
        for invalid in [[row, task(Fixture.root)], [row, collision], [task("")], [task("../")]] {
            #expect(throws: Problem.self) { try compare(invalid, []) }
            #expect(throws: Problem.self) { try compare([], invalid) }
            #expect(throws: Problem.self) { try Changes.missing(in: invalid) }
        }
        let oversized = Array(repeating: row, count: PlanPolicy.maxItems + 1)
        #expect(throws: Problem.self) { try compare([], oversized) }
        var malformed = row
        malformed.title = "任务\n名称"
        #expect(throws: Problem.self) { try compare([row], [malformed]) }
        #expect(throws: Problem.self) {
            let rows = [row, task(Fixture.child)]
            return try compare(rows, rows, before: catalog(), after: catalog(date: Date(timeIntervalSince1970: .nan)))
        }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Changes.make(before: [], beforeCatalog: nil, after: [row], afterCatalog: nil,
                                    firstRead: true, at: Fixture.start)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func maximumLiveSetDoesNotCreateBaselineNoiseOrTruncateChanges() throws {
        let current = (0..<PlanPolicy.maxRemote).map { task("remote\($0)") }
        let baseline = try compare([], current, baseline: true)
        #expect(baseline.taskCount == PlanPolicy.maxRemote && baseline.rows.isEmpty)
        let delta = try compare([], current)
        #expect(delta.count(.added) == PlanPolicy.maxRemote && delta.rows.last?.itemID == current.last?.id)
        let excessive = current + [task(Fixture.other)]
        #expect(throws: Problem.self) { try compare([], excessive) }
    }
}
