import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OmniTaskTreeTests {
    private enum Sample {
        static let root = "root", first = "first", second = "second", nested = "nested", last = "last"
        static let history = "root.1", pastChild = "first.1"
        static let title = "示例任务"
        static let project = OmniCatalog.Project(id: "sample", name: "试读", folderID: nil)
        static let links = [first: root, second: root, nested: second, last: nested]
        static let order = [root, first, second, nested, last]

        static func item(_ id: String) -> PlanItem {
            PlanItem(title: title, origin: .omniFocus, remoteID: id)
        }

        static func catalog(_ ids: [String] = order, parents: [String: String] = links) -> OmniCatalog {
            OmniCatalog(folders: [], projects: [project], taskIDs: ids, parents: parents)
        }
    }

    private typealias S = Sample

    @Test func fullOutlineRetainsOwnDatesAndOrderEvenWhenLocalOrderDiffers() throws {
        var parent = S.item(S.root)
        parent.planned = PlanPolicy.calendar.startOfDay(for: .now)
        let first = S.item(S.first), second = S.item(S.second), nested = S.item(S.nested)
        var last = S.item(S.last)
        last.planned = PlanFilter(scope: .day).interval.end
        last.status = .done
        let items = [last, second, first, parent, nested]
        let tree = try OmniTaskTree(catalog: S.catalog(), items: items)
        #expect(tree.children(of: parent) == [first, second])
        #expect(tree.children(of: second) == [nested])
        #expect(tree.children(of: nested) == [last])
        #expect(tree.children(of: first).isEmpty)
        #expect(tree.parent(of: parent) == nil)
        #expect(tree.parent(of: last) == nested)
        #expect(tree.parent(of: second) == parent)
    }

    @Test func absentCatalogLocalRowsAndMissingOrStaleIdentitiesCannotAttach() throws {
        let parent = S.item(S.root), child = S.item(S.first), local = PlanItem(title: S.title)
        var missing = S.item(S.second)
        missing.missing = true
        let items = [local, child, missing, parent]
        let legacy = try OmniTaskTree(catalog: nil, items: items)
        #expect(legacy.children(of: parent).isEmpty && legacy.parent(of: child) == nil)
        let catalog = S.catalog([S.root, S.first], parents: [S.first: S.root])
        let tree = try OmniTaskTree(catalog: catalog, items: items)
        #expect(tree.children(of: parent) == [child])
        var stale = child
        stale.remoteID = S.root
        var removed = parent
        removed.missing = true
        for other in [local, missing, stale, removed, S.item(S.root), S.item(S.first)] {
            #expect(tree.children(of: other).isEmpty && tree.parent(of: other) == nil)
        }
    }

    @Test func cancelledGroupsRemainInDetailsButCanBeSkippedForCalendar() throws {
        let parent = S.item(S.root), first = S.item(S.first), last = S.item(S.last)
        var group = S.item(S.second), nested = S.item(S.nested)
        group.status = .cancelled
        nested.status = .cancelled
        let items = [parent, first, group, nested, last]
        let full = try OmniTaskTree(catalog: S.catalog(), items: items)
        let visible = try OmniTaskTree(catalog: S.catalog(), items: items, includeCancelled: false)
        #expect(full.children(of: parent) == [first, group] && full.parent(of: last) == nested)
        #expect(visible.children(of: parent) == [first, last] && visible.parent(of: last) == parent)
        #expect(visible.children(of: group).isEmpty && visible.parent(of: nested) == nil)
    }

    @Test func repetitionHistoryNeverJoinsTheActiveFamily() throws {
        let ids = [S.root, S.first, S.history, S.pastChild]
        let states = Dictionary(uniqueKeysWithValues: ids.map {
            ($0, OmniCatalog.CompletionState(repeating: $0 == S.root, past: TaskLinkPolicy.isOccurrenceID($0), modified: nil))
        })
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ids, parents: [S.first: S.root, S.pastChild: S.history],
                                  tags: [], plannedDates: [:], displayOnly: [], completionStates: states)
        let active = S.item(S.root), child = S.item(S.first), history = S.item(S.history), old = S.item(S.pastChild)
        let tree = try OmniTaskTree(catalog: catalog, items: [history, child, old, active])
        #expect(tree.children(of: active) == [child] && tree.parent(of: child) == active)
        #expect(tree.children(of: history) == [old] && tree.parent(of: old) == history)
    }

    @Test func malformedGraphsAndTasksFailBeforePresentation() {
        let items = S.order.map(S.item)
        for links in [[S.first: S.history], [S.root: S.first, S.first: S.root], [S.first: S.first]] {
            #expect(throws: Problem.self) { try OmniTaskTree(catalog: S.catalog(parents: links), items: items) }
        }
        let rest = Array(items.dropFirst())
        var duplicate = S.item(S.root), unrelated = S.item(S.root), invalid = S.item(S.root)
        duplicate.id = items[1].id
        unrelated.project = PlanFacet(id: S.project.id, path: [S.project.name])
        invalid.title = ""
        for bad in [duplicate, unrelated, invalid] {
            #expect(throws: Problem.self) { try OmniTaskTree(catalog: S.catalog(), items: [bad] + rest) }
        }
        let deep = (0...PlanPolicy.maxDepth).map { "task\($0)" }
        let parents = Dictionary(uniqueKeysWithValues: zip(deep.dropFirst(), deep))
        #expect(throws: Problem.self) {
            try OmniTaskTree(catalog: S.catalog(deep, parents: parents), items: deep.map(S.item))
        }
    }

    @Test func largestSiblingListIsIndexedOnceBySourceOrder() throws {
        let ids = (0..<PlanPolicy.maxRemote).map { "task\($0)" }
        let parent = try #require(ids.first)
        let parents = Dictionary(uniqueKeysWithValues: ids.dropFirst().map { ($0, parent) })
        let items = ids.map(S.item)
        let tree = try OmniTaskTree(catalog: S.catalog(ids, parents: parents), items: items.reversed())
        let root = try #require(items.first)
        let children = tree.children(of: root)
        #expect(children.map(\.id) == items.dropFirst().map(\.id))
        #expect(children.allSatisfy { tree.parent(of: $0)?.id == root.id })
    }

    @Test func cancelledIndexDoesNotExposePartialResults() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try OmniTaskTree(catalog: S.catalog(), items: S.order.map(S.item))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
