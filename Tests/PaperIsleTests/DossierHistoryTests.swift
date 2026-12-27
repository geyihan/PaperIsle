import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目知识档案的手动留档和变化")
struct DossierHistoryTests {
    private typealias History = ProjectDossierHistory
    private typealias Policy = DossierHistoryPolicy

    private enum Sample {
        static let now = ActionFixture.now
        static let day = PlanPolicy.calendar.startOfDay(for: now)
        static let customer = OmniCatalog.Folder(id: "folder_alpha", name: "合成客户", parentID: nil)
        static let other = OmniCatalog.Folder(id: "folder_beta", name: customer.name, parentID: nil)
        static let project = PlanFacet(id: "project_alpha", path: [customer.name, "合成项目"])
        static let sibling = PlanFacet(id: "project_beta", path: project.path)
        static let parent = "phase_parent", child = "phase_child", peer = "phase_peer"
        static let title = "合成任务标题", renamed = "合成任务新标题", note = "合成任务备注", reason = "合成改期原因"
        static let malformed = Data("损坏的合成档案".utf8)

        private enum Field {
            static let schema = "schema", rows = "rows", total = "total", moves = "moves"
        }

        static func invalidArchives(_ saved: Data) throws -> [Data] {
            typealias Object = [String: Any]
            let valid = try #require(JSONSerialization.jsonObject(with: saved) as? Object)
            var future = valid, duplicate = valid, inconsistent = valid, edited = valid
            future[Field.schema] = Policy.schema + 1
            let rows = try #require(valid[Field.rows] as? [Object])
            duplicate[Field.rows] = rows + rows
            var row = try #require(rows.first)
            let moves = try #require(row[Field.moves] as? Int)
            row[Field.moves] = moves + 1
            edited[Field.rows] = [row]
            row[Field.total] = Int.max
            inconsistent[Field.rows] = [row]
            let oversized = Data(repeating: .zero, count: Policy.maxBytes + 1)
            let invalid = [Data(), malformed, Data(saved.dropLast()), oversized]
            return try invalid + [future, duplicate, inconsistent, edited].map {
                try JSONSerialization.data(withJSONObject: $0)
            }
        }

        static func time(_ index: Int) -> Date {
            now.addingTimeInterval(TimeInterval(index) * ActionRules.Limits.tick)
        }

        static func task(_ id: String = child, project: PlanFacet = Sample.project) -> PlanItem {
            PlanItem(title: title, origin: .omniFocus, project: project, remoteID: id, note: note)
        }

        static func context(folder: String? = customer.id, sources: CustomerSources = .omni,
                            projectID: String = project.id) -> ReportContext {
            .init(kind: .project, date: day,
                  filter: .init(project: .project(projectID), folderID: folder, sources: sources))
        }
    }

    private typealias F = Sample

    private func history(_ home: URL, _ items: [PlanItem], at opened: Date = F.now,
                         synced: Date = F.now, context: ReportContext = F.context(),
                         folder: String = F.customer.id, parents: [String: String] = [:],
                         work: PlanWorkScope = .init(), deliveryContext: ReportContext? = nil) throws -> History {
        let catalog = OmniCatalog(
            folders: [F.customer, F.other],
            projects: [.init(id: F.project.id, name: F.project.name, folderID: folder, status: .active),
                       .init(id: F.sibling.id, name: F.sibling.name, folderID: F.customer.id, status: .active)],
            taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents
        )
        let delivery = try ProjectDelivery(context: deliveryContext ?? context, catalog: catalog, items: items,
                                           work: work, now: opened)
        return try History(home: home, context: context, delivery: delivery, catalog: catalog,
                           work: work, opened: opened, synced: synced)
    }

    @Test func manualFirstSnapshotCountsLeavesOnlyAndDoesNotStoreText() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let file = f.home.appending(path: Policy.file)
        var child = F.task()
        child.key = f.key
        child.milestone = true
        child.due = F.time(-1)
        child.moves = [.init(from: nil, to: F.day, reason: F.reason, at: F.now)]
        var peer = F.task(F.peer)
        peer.status = .done
        let items = [F.task(F.parent), child, peer]
        let parents = [F.child: F.parent]
        let first = try history(f.home, items, parents: parents)
        try first.checkRevision()
        #expect(first.snapshots.isEmpty && first.coverageStart == nil && first.difference == nil)
        #expect(first.canConfirm && first.current.date == F.now && first.current.synced == F.now)
        #expect(first.current.total == 2 && first.current.pending == 1 && first.current.undated == 1)
        #expect(first.current.completed == 0 && first.current.overdue == 1)
        #expect(first.current.moves == 1 && first.current.milestones == 1)
        #expect(throws: Problem.self) { try first.confirm(checking: { throw PlanWorkScope.outside }) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try first.confirm(checking: {})
        let saved = try Data(contentsOf: file)
        let sameTime = try history(f.home, items, parents: parents)
        #expect(!sameTime.canConfirm && sameTime.difference == nil && !sameTime.truncated)
        for hidden in [F.customer.name, F.customer.id, F.project.name, F.project.id, F.child, F.title,
                       F.note, F.reason, child.id.uuidString, f.key.library.uuidString, f.key.document.uuidString] {
            #expect(saved.range(of: Data(hidden.utf8)) == nil)
        }
        let reopened = try history(f.home, items, at: F.time(1), synced: F.time(1), parents: parents)
        #expect(reopened.snapshots == [first.current] && reopened.coverageStart == F.now)
        #expect(!reopened.canConfirm && reopened.difference == nil)
        #expect(throws: Problem.self) { try reopened.confirm(checking: {}) }
        #expect(try Data(contentsOf: file) == saved)
    }

    @Test func reorderingIsNotAChangeAndUnconfirmedPreviewsCannotStandInForRecordedSnapshots() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var row = F.task()
        let peer = F.task(F.peer)
        let original = try history(f.home, [row, peer])
        try original.confirm(checking: {})
        let preview = try history(f.home, [peer, row], at: F.time(1))
        #expect(!preview.canConfirm && preview.difference == nil)
        row.title = F.renamed
        #expect(throws: Problem.self) { try history(f.home, [row, peer]).confirm(checking: {}) }
        let changed = try history(f.home, [row, peer], at: F.time(2))
        let delta = try #require(changed.difference)
        #expect(changed.canConfirm && delta.contentChanged && !delta.membersChanged && delta.total == 0)
        #expect(throws: Problem.self) { try changed.difference(from: preview.current, to: changed.current) }
        #expect(throws: Problem.self) { try changed.difference(from: original.current, to: preview.current) }
    }

    @Test func futureMilestoneDeadlineAloneChangesTheSnapshotWithoutAddingAMove() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var row = F.task()
        row.milestone = true
        let calendar = PlanPolicy.calendar
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: F.now))
        let followingDay = try #require(calendar.date(byAdding: .day, value: 1, to: tomorrow))
        row.due = tomorrow
        let initial = try history(f.home, [row])
        try initial.confirm(checking: {})

        row.due = followingDay
        let changed = try history(f.home, [row], at: F.time(1))
        let delta = try #require(changed.difference)
        #expect(changed.canConfirm && delta.contentChanged && !delta.membersChanged)
        #expect(delta.before.scope == delta.after.scope && delta.before.members == delta.after.members)
        #expect(delta.before.milestones == 1 && delta.milestones == 0 && delta.moves == 0)
        #expect(delta.before.overdue == 0 && delta.after.overdue == 0 && delta.total == 0)
        try changed.confirm(checking: {})
        let reopened = try history(f.home, [row], at: F.time(2))
        #expect(reopened.snapshots == [initial.current, changed.current])
        #expect(!reopened.canConfirm && reopened.difference == nil)
    }

    @Test func statusChangesAndNewOccurrencesAreSeparate() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var row = F.task()
        row.due = F.time(-1)
        let initial = try history(f.home, [row])
        try initial.confirm(checking: {})
        row.status = .done
        row.completed = F.time(1)
        row.milestone = true
        row.moves = [.init(from: nil, to: F.day, reason: F.reason, at: F.time(1))]
        let finished = try history(f.home, [row], at: F.time(1))
        let change = try #require(finished.difference)
        #expect(change.before == initial.current && change.after == finished.current)
        #expect(change.contentChanged && !change.membersChanged && change.total == 0)
        #expect(change.completed == 1 && change.pending == -1 && change.overdue == -1)
        #expect(change.undated == 0 && change.moves == 1 && change.milestones == 1)
        try finished.confirm(checking: {})
        row.reviewID = UUID()
        let next = try history(f.home, [row], at: F.time(2))
        let replacement = try #require(next.difference)
        #expect(replacement.membersChanged && replacement.total == 0 && replacement.completed == 0)
        #expect(try next.difference(from: initial.current, to: finished.current) == change)
        #expect(try next.difference(from: initial.current, to: next.current).membersChanged)
        #expect(throws: Problem.self) { try next.difference(from: next.current, to: initial.current) }
        #expect(throws: Problem.self) { try next.difference(from: initial.current, to: initial.current) }
    }

    @Test func scopeAndSourceSelectionCannotRevealOtherHistory() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let rows = [F.task(), F.task(F.peer, project: F.sibling), PlanItem(title: F.title, project: F.project)]
        let initial = try history(f.home, rows)
        try initial.confirm(checking: {})
        let later = F.time(1)
        let mixed = try history(f.home, rows, at: later, context: F.context(sources: .all))
        let other = try history(f.home, rows, at: later, context: F.context(projectID: F.sibling.id))
        let moved = try history(f.home, rows, at: later, context: F.context(folder: F.other.id), folder: F.other.id)
        let unfiltered = try history(f.home, rows, at: later, context: F.context(folder: nil))
        let narrowed = try history(f.home, rows, at: later, work: .init(includedFolders: [F.customer.id]))
        #expect(initial.current.total == 1 && mixed.current.total == 2)
        for separate in [mixed, other, moved, unfiltered, narrowed] {
            #expect(separate.snapshots.isEmpty && separate.coverageStart == nil && separate.difference == nil)
            #expect(separate.current.members != initial.current.members)
            #expect(throws: Problem.self) { try separate.difference(from: initial.current, to: separate.current) }
        }
        #expect(throws: Problem.self) {
            try history(f.home, rows, at: later, deliveryContext: F.context(projectID: F.sibling.id))
        }
        #expect(throws: Problem.self) {
            try history(f.home, rows, at: later, deliveryContext: F.context(sources: .all))
        }
        // With no tasks, only the original filter distinguishes these scopes.
        for otherFilter in [F.context(folder: nil), F.context(sources: .all)] {
            #expect(throws: Problem.self) {
                try history(f.home, [], at: later, context: otherFilter, deliveryContext: F.context())
            }
        }
        #expect(throws: Problem.self) { try history(f.home, rows, at: later, folder: F.other.id) }
        for work in [PlanWorkScope(excludedProjects: [F.project.id]), .init(includedFolders: [F.other.id])] {
            #expect(throws: Problem.self) { try history(f.home, rows, at: later, work: work) }
        }
        #expect(try history(f.home, rows, at: later).snapshots == [initial.current])
    }

    @Test func retentionDropsOnlyTheOldestFromTheSelectedScope() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let mixed = F.context(sources: .all)
        var row = F.task()
        let other = try history(f.home, [row], context: mixed)
        try other.confirm(checking: {})
        var observed = [DossierHistorySnapshot]()
        for index in 0...Policy.maxSnapshots {
            row.milestone = index.isMultiple(of: 2)
            let next = try history(f.home, [row], at: F.time(index))
            #expect(!next.truncated)
            try next.confirm(checking: {})
            observed.append(next.current)
        }
        let later = F.time(Policy.maxSnapshots + 1)
        let result = try history(f.home, [row], at: later)
        #expect(result.snapshots == Array(observed.dropFirst()))
        #expect(result.truncated && result.coverageStart == F.time(1))
        let expired = try #require(observed.first)
        #expect(throws: Problem.self) { try result.difference(from: expired, to: result.current) }
        let unrelated = try history(f.home, [row], at: later, context: mixed)
        #expect(!unrelated.truncated && unrelated.snapshots == [other.current])
    }

    @Test func clearingMissingArchiveIsReadOnlyAndClearingSavedHistoryInvalidatesOldWindows() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let file = f.home.appending(path: Policy.file)
        try History.clear(home: f.home)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        var row = F.task()
        let first = try history(f.home, [row])
        try first.confirm(checking: {})
        row.milestone = true
        let changed = try history(f.home, [row], at: F.time(1))
        #expect(changed.canConfirm)
        try History.clear(home: f.home)
        let emptied = try Data(contentsOf: file)
        #expect(throws: Problem.self) { try changed.checkRevision() }
        #expect(throws: Problem.self) { try changed.confirm(checking: {}) }
        #expect(try Data(contentsOf: file) == emptied)
        let fresh = try history(f.home, [row], at: F.time(1))
        #expect(fresh.snapshots.isEmpty && fresh.coverageStart == nil && !fresh.truncated)
        #expect(fresh.canConfirm && fresh.difference == nil)
        try fresh.confirm(checking: {})
        #expect(try history(f.home, [row], at: F.time(2)).snapshots == [fresh.current])
    }

    @Test func contendedDirectoryDoesNotRunTheCommitOrEraseHistory() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let file = f.home.appending(path: Policy.file)
        var row = F.task()
        try history(f.home, [row]).confirm(checking: {})
        let saved = try Data(contentsOf: file)
        row.title = F.renamed
        let pending = try history(f.home, [row], at: F.time(1))
        let other = try LocalArchiveFile<Policy>(home: f.home)
        try other.exclusively {
            var reached = false
            #expect(throws: Problem.self) { try pending.confirm { reached = true } }
            #expect(!reached)
            #expect(throws: Problem.self) { try History.clear(home: f.home) }
            let retained = try Data(contentsOf: file)
            #expect(retained == saved)
        }
        try pending.confirm(checking: {})
        #expect(try Data(contentsOf: file) != saved)
    }

    @Test func staleWindowsAndDamagedArchivesCannotReplaceExistingBytes() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let rows = [F.task()]
        let file = f.home.appending(path: Policy.file)
        let first = try history(f.home, rows)
        let stale = try history(f.home, rows, at: F.time(1))
        try first.confirm(checking: {})
        let saved = try Data(contentsOf: file)
        #expect(throws: Problem.self) { try stale.checkRevision() }
        #expect(throws: Problem.self) { try stale.confirm(checking: {}) }
        #expect(throws: Problem.self) { try history(f.home, rows, synced: F.time(1)) }
        #expect(throws: Problem.self) {
            try history(f.home, rows, at: F.time(-1), synced: F.time(-1)).confirm(checking: {})
        }
        #expect(try Data(contentsOf: file) == saved)
        for damaged in try F.invalidArchives(saved) {
            try damaged.write(to: file)
            #expect(throws: Problem.self) { try history(f.home, rows, at: F.time(1)) }
            #expect(throws: Problem.self) { try stale.confirm(checking: {}) }
            #expect(throws: Problem.self) { try History.clear(home: f.home) }
            #expect(try Data(contentsOf: file) == damaged)
        }
    }
}
