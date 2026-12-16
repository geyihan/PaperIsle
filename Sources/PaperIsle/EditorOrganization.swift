import Foundation
import IsleCore

/// Reconcile a live editor with a newly loaded library. The caller verifies the
/// opened root and adopts current as the new base (including its manual rank).
struct EditorOrganization {
    static func merge(original: Document, current: Document, input: EditorInput, in library: Library) throws -> EditorInput {
        guard input.libraryID == library.id, original.id == current.id,
              library.documents.count <= Policy.maxTopics else { throw WritingPolicy.stale }
        let matches = library.documents.filter { $0.id == current.id }
        guard matches.count == 1, let stored = matches.first else { throw WritingPolicy.stale }
        for document in [original, current] {
            if let rank = document.position, !(Int.zero..<Policy.maxTopics).contains(rank) { throw WritingPolicy.stale }
            guard try Organization.tags(document.tags) == document.tags else { throw WritingPolicy.stale }
        }

        var projected = original
        projected.position = current.position
        projected.folderID = current.folderID
        projected.tags = current.tags
        guard projected == current, stored == current else { throw WritingPolicy.stale }

        // Swift string equality ignores differences in Unicode normalization.
        // Draft fingerprints cover all stored strings except extracted segments.
        let fingerprint = LibraryBaseline.digest(current, path: nil)
        for snapshot in [projected, stored] {
            guard LibraryBaseline.digest(snapshot, path: nil) == fingerprint else { throw WritingPolicy.stale }
            for (left, right) in zip(snapshot.sources, current.sources) {
                guard left.segments.elementsEqual(right.segments, by: {
                    $0.locator.utf8.elementsEqual($1.locator.utf8) && $0.text.utf8.elementsEqual($1.text.utf8)
                }) else { throw WritingPolicy.stale }
            }
        }

        var result = input
        if input.folderID == original.folderID {
            result.folderID = current.folderID
        } else if current.folderID != original.folderID && current.folderID != input.folderID {
            throw WritingPolicy.stale
        }
        // An old folder may already have been removed after its contents moved.
        for id in Set([current.folderID, result.folderID].compactMap { $0 }) {
            guard library.folders.lazy.filter({ $0.id == id }).count == 1 else { throw WritingPolicy.stale }
        }
        result.tags = try mergeTags(original: original.tags, current: current.tags, raw: input.tags)
        return result
    }

    private static func sameLabel(_ left: String?, _ right: String?) -> Bool {
        guard let left, let right else { return left == right }
        return left.utf8.elementsEqual(right.utf8)
    }

    private static func mergeTags(original: [String], current: [String], raw: String) throws -> String {
        guard raw.utf8.count <= LibraryTags.maxInputBytes,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { throw DraftPolicy.invalid }
        // A partial token such as a trailing separator is valid draft text until
        // we actually need to reconcile concurrent changes to the tags.
        guard !original.elementsEqual(current, by: sameLabel) else { return raw }
        let edited = try LibraryTags.parse(raw)
        if edited.elementsEqual(current, by: sameLabel) { return raw }
        if edited.elementsEqual(original, by: sameLabel) { return current.joined(separator: LibraryTags.separator) }

        func index(_ labels: [String]) -> [String: String] {
            Dictionary(labels.map { (Organization.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        }
        let base = index(original), local = index(edited), remote = index(current)
        // A missing old key plus a new one could be a rename. Never turn
        // competing renames (or a deletion vs. rename) into unrelated labels.
        let removedByBoth = Set(base.keys).subtracting(local.keys).subtracting(remote.keys)
        guard removedByBoth.isEmpty ||
                Set(local.keys).subtracting(base.keys) == Set(remote.keys).subtracting(base.keys)
        else { throw WritingPolicy.stale }

        let common = Set(local.keys).intersection(remote.keys)
        let oldOrder = original.map(Organization.key).filter(common.contains)
        let localKeys = edited.map(Organization.key), remoteKeys = current.map(Organization.key)
        let localOrder = localKeys.filter(common.contains), remoteOrder = remoteKeys.filter(common.contains)
        let order: [String]
        if localOrder == remoteOrder || remoteOrder == oldOrder {
            order = localKeys + remoteKeys.filter { local[$0] == nil }
        } else if localOrder == oldOrder {
            order = remoteKeys + localKeys.filter { remote[$0] == nil }
        } else {
            throw WritingPolicy.stale
        }

        let merged = try order.compactMap { key -> String? in
            let old = base[key], mine = local[key], theirs = remote[key]
            if sameLabel(mine, old) { return theirs }
            guard sameLabel(theirs, old) || sameLabel(mine, theirs) else { throw WritingPolicy.stale }
            return mine
        }
        let checked = try Organization.tags(merged)
        return checked.elementsEqual(edited, by: sameLabel) ? raw : checked.joined(separator: LibraryTags.separator)
    }
}
