import Foundation
import IsleCore

extension OmniCompletionIntent {
    /// The ID of a repeating action continues to represent the next scheduled
    /// task. Its completed copy, including its children, is a separate tree.
    @MainActor
    func verify(source: String, result: String, completed: Bool, store: PlanStore) throws {
        let stale = PlanArchivePolicy.stale
        guard let catalog = store.catalog, let states = catalog.completionStates,
              let resultState = states[result] else { throw stale }
        let occurrence = result != source
        if occurrence {
            guard state.repeating, completed, resultState.past,
                  TaskLinkPolicy.isOccurrence(result, of: source),
                  let next = states[source], !next.past,
                  store.items.contains(where: {
                      $0.remoteID == source && !$0.missing && $0.status == .todo
                  }) else { throw stale }
        } else if resultState.past {
            throw stale
        }
        let verified = OmniCompletionIntent(id: result, catalog: catalog, state: resultState)
        if occurrence {
            guard verified.descendants.count == descendants.count else { throw stale }
            // Each copied action gets its own occurrence suffix. Check its
            // source and parent rather than assuming all suffixes are equal.
            var copies = [source: result]
            for child in verified.descendants.keys {
                guard states[child]?.past == true, let original = TaskLinkPolicy.occurrenceSource(child),
                      copies.updateValue(child, forKey: original) == nil else { throw stale }
            }
            for (child, parent) in descendants {
                guard let copy = copies[child], let copiedParent = copies[parent],
                      verified.descendants[copy] == copiedParent else { throw stale }
            }
        } else {
            guard verified.descendants == descendants else { throw stale }
        }
        guard completed else { return }
        for row in store.items where !row.missing {
            guard let id = row.remoteID, id == result || verified.descendants[id] != nil else { continue }
            guard row.status == .cancelled || (row.status == .done && row.completed != nil) else { throw stale }
        }
    }
}
