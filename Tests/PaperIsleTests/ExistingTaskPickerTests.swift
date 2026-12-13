import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("文档关联已有任务")
struct ExistingTaskPickerTests {
    private enum Sample {
        static let title = "核对记录"
        static let label = "Desk"
        static let note = "本机私密备注"
        static let group = "读书小组"
        static let project = PlanFacet(id: "reading", path: [group, "周报"])
        static let tag = PlanFacet(id: "review", path: ["分类", label])
        static let first = "first", second = "second", other = "other", past = "past"
        static let child = "child", history = "series.4"

        static func task(_ id: String, title: String = title, project: PlanFacet? = nil,
                         tags: [PlanFacet] = []) -> PlanItem {
            PlanItem(title: title, origin: .omniFocus, project: project, tags: tags, remoteID: id, note: note)
        }
    }
    private typealias S = Sample

    @Test func findsTitleProjectHierarchyTagAndInboxWithoutReadingLocalNotes() throws {
        let a = S.task(S.first, project: S.project, tags: [S.tag])
        let b = S.task(S.second, title: S.second)
        let index = try ExistingTaskIndex(items: [a, b], catalog: nil, linked: [])
        for text in [S.title, S.group, S.project.fullName, S.tag.fullName, S.label.lowercased()] {
            #expect(try index.matches(text).map(\.id) == [a.id])
        }
        #expect(try index.matches(OmniSyncUI.inbox).map(\.id) == [b.id])
        #expect(try index.matches(S.note).isEmpty)
        #expect(try index.matches(" ").map(\.id) == [a.id, b.id])
    }

    @Test func identicalPathsAndNamesRetainIndependentIdentifiers() throws {
        let first = S.task(S.first, project: S.project)
        let other = PlanFacet(id: S.other, path: S.project.path)
        let second = S.task(S.second, project: other)
        let inbox = S.task(S.other)
        let index = try ExistingTaskIndex(items: [first, second, inbox], catalog: nil, linked: [])
        let rows = try index.matches(S.title)
        #expect(rows.map(\.disambiguator) == [S.first, S.second, nil])
        #expect(rows.map(\.id) == [first.id, second.id, inbox.id])
        #expect(rows.map(\.project) == [S.project.fullName, S.project.fullName, OmniSyncUI.inbox])
    }

    @Test func excludesAlreadyLinkedUnreachableCancelledAndNonRemoteTasks() throws {
        var linked = S.task(S.first)
        linked.key = EntryKey(library: UUID(), document: UUID())
        var gone = S.task("gone")
        gone.missing = true
        var cancelled = S.task("cancelled")
        cancelled.status = .cancelled
        let available = S.task(S.other)
        let tasks = [linked, S.task(S.second), gone, cancelled, S.task(S.history), PlanItem(title: S.title), available]
        let index = try ExistingTaskIndex(items: tasks, catalog: nil, linked: [S.second])
        #expect(index.rows.map(\.id) == [available.id])
        #expect(try index.matches(S.title).map(\.id) == [available.id])
    }

    @Test func aHistoricalParentHidesItsChildrenEvenWhenOnlyAChildMatches() throws {
        let ids = [S.first, S.child, S.past, S.history]
        let states = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, OmniCatalog.CompletionState(repeating: false, past: id == S.past || id == S.history, modified: nil))
        })
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ids, parents: [S.child: S.past],
                                  tags: [], plannedDates: [:], displayOnly: [], completionStates: states)
        let items = ids.map { S.task($0, title: $0) }
        let index = try ExistingTaskIndex(items: items, catalog: catalog, linked: [])
        #expect(index.rows.map(\.item.title) == [S.first])
        #expect(try index.matches(S.child).isEmpty)
    }

    @Test func malformedSearchOrInconsistentSnapshotsFailClosed() throws {
        let a = S.task(S.first)
        let index = try ExistingTaskIndex(items: [a], catalog: nil, linked: [])
        for text in [S.title + "\n", "\0", String(repeating: S.first, count: PlannerLayout.filterLimit)] {
            #expect(throws: Problem.self) { try index.matches(text) }
        }
        let empty = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:])
        #expect(throws: Problem.self) { try ExistingTaskIndex(items: [a], catalog: empty, linked: []) }
        #expect(throws: Problem.self) { try ExistingTaskIndex(items: [a, S.task(S.first)], catalog: nil, linked: []) }
        #expect(throws: Problem.self) { try ExistingTaskIndex(items: [a], catalog: nil, linked: [""]) }
    }

    @Test func searchReachesLastTaskBeyondTheInitialVisiblePage() throws {
        let tasks = (1...PlanPolicy.maxRemote).map { S.task(String($0), title: String($0)) }
        let index = try ExistingTaskIndex(items: tasks, catalog: nil, linked: [])
        #expect(index.rows.count == PlanPolicy.maxRemote)
        #expect(try index.matches(String(PlanPolicy.maxRemote)).map(\.id) == [tasks.last?.id])
    }
}
