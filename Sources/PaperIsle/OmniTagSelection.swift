import Foundation
import IsleCore

extension PlanPreferences {
    func checkEditedTags(_ next: [PlanFacet], replacing previous: [PlanFacet], catalog: OmniCatalog?) throws {
        let existing = Set(previous.map(\.id))
        let managed = quadrantConfig?.managed ?? []
        for tag in next where managed.contains(tag.id) && !existing.contains(tag.id) {
            if tag.id.hasPrefix(PlanPolicy.localPrefix), try PlanFacet.local(tag.name) == tag { continue }
            guard catalog?.tags?.contains(tag) == true else { throw OmniWritePolicy.invalidChoice }
        }
        try catalog?.checkLocalTagChanges(next.map(\.id), replacing: previous.map(\.id))
    }
}

/// Picker changes add one ID at a time. Never infer an edit from a catalog refresh.
extension OmniCatalog {
    func selectingTag(_ next: [String], replacing previous: [String]) -> [String] {
        guard next.count <= PlanPolicy.maxTags, Set(next).count == next.count else { return previous }
        guard let tags else { return next }
        let existing = Set(previous)
        let added = next.filter { !existing.contains($0) }
        guard added.count == OmniWritePolicy.one, let id = added.first,
              let candidate = tags.first(where: { $0.id == id }) else { return next }
        // Never evict a valid sibling on behalf of a dropped tag or group.
        guard (try? checkTagSelection([id])) != nil else { return previous }
        guard let groups = mutuallyExclusiveTagIDs, !groups.isEmpty,
              candidate.path.count > OmniWritePolicy.one else { return next }
        let path = candidate.path.dropLast()
        guard tags.contains(where: { groups.contains($0.id) && $0.path.elementsEqual(path) }) else { return next }
        let remove = Set(tags.lazy.filter {
            existing.contains($0.id) && $0.path.dropLast().elementsEqual(path)
        }.map(\.id))
        return next.filter { !remove.contains($0) }
    }

    /// A local item may legitimately retain detached IDs or inactive tags.
    /// Check newly attached catalog tags and only their own exclusive groups.
    func checkLocalTagChanges(_ next: [String], replacing previous: [String] = []) throws {
        guard next.count <= PlanPolicy.maxTags, Set(next).count == next.count else { throw PlanPolicy.invalid }
        let added = Set(next).subtracting(previous)
        guard !added.isEmpty, let tags else { return }
        let known = tags.filter { added.contains($0.id) }
        guard !known.isEmpty else { return }
        try checkTagSelection(known.map(\.id))
        guard let exclusive = mutuallyExclusiveTagIDs, !exclusive.isEmpty else { return }
        let groups = Set(tags.lazy.filter { exclusive.contains($0.id) }.map(\.path))
        let affected = Set(known.map { Array($0.path.dropLast()) }).intersection(groups)
        guard !affected.isEmpty else { return }
        let kept = Set(next).intersection(previous)
        guard !tags.contains(where: { kept.contains($0.id) && affected.contains(Array($0.path.dropLast())) })
        else { throw Problem("新标签与保留的互斥标签冲突，请先核对任务标签。") }
    }

    /// The live script still rechecks these rules immediately before a write.
    func checkTagSelection(_ ids: [String]) throws {
        guard let tags, ids.count <= PlanPolicy.maxTags else { throw OmniWritePolicy.invalidChoice }
        let wanted = Set(ids)
        guard wanted.count == ids.count else { throw OmniWritePolicy.invalidChoice }
        let choices = tags.filter { wanted.contains($0.id) }
        guard choices.count == wanted.count else { throw OmniWritePolicy.invalidChoice }
        let dropped = droppedTagIDs ?? []
        let groups = mutuallyExclusiveTagIDs ?? []
        let disabled = Set(tags.lazy.filter { dropped.contains($0.id) }.map(\.path))
        let exclusive = Set(tags.lazy.filter { groups.contains($0.id) }.map(\.path))
        var assigned = Set<[String]>()
        for choice in choices {
            if !disabled.isEmpty && choice.path.indices.contains(where: { disabled.contains(Array(choice.path[...$0])) }) {
                throw OmniWritePolicy.invalidChoice
            }
            let parent = Array(choice.path.dropLast())
            if exclusive.contains(parent), !assigned.insert(parent).inserted {
                throw Problem("同一互斥组只能选择一个标签。")
            }
        }
    }
}
