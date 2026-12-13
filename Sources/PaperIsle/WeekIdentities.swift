import Foundation

/// A source and its saved occurrences have distinct review identities even
/// though OmniFocus keeps using the same active task ID. Do not match by title.
enum WeekIdentities {
    static func series(in items: [PlanItem]) -> Set<String> {
        Set(items.compactMap { $0.remoteID.flatMap(TaskLinkPolicy.occurrenceSource) })
    }

    /// Mark the entire series, including missing rows retained for recovery.
    /// Explicitly storing an unchanged UUID distinguishes it from lost metadata.
    static func mark(_ items: inout [PlanItem], sources: Set<String>) {
        guard !sources.isEmpty else { return }
        for index in items.indices where items[index].reviewID == nil {
            guard let id = items[index].remoteID,
                  sources.contains(id) || TaskLinkPolicy.isOccurrenceID(id) else { continue }
            items[index].reviewID = items[index].id
        }
    }

    /// A review ID may coincide with another row's task ID only when a
    /// completed copy inherited its own source's original schedule.
    static func validate(_ items: [PlanItem]) throws {
        guard items.contains(where: { $0.reviewID != nil }) else { return }
        let sources = series(in: items)
        var assigned = Set<UUID>(), owners = [UUID: String]()
        for item in items {
            guard assigned.insert(item.reviewIdentity).inserted else { throw PlanArchivePolicy.stale }
            let inSeries = item.remoteID.map { sources.contains($0) || TaskLinkPolicy.isOccurrenceID($0) } ?? false
            guard inSeries == (item.reviewID != nil) else { throw PlanArchivePolicy.invalidSync }
            if inSeries { owners[item.id] = item.remoteID }
        }
        for item in items {
            guard let reviewID = item.reviewID, reviewID != item.id, let owner = owners[reviewID] else { continue }
            guard let remote = item.remoteID, TaskLinkPolicy.isOccurrence(remote, of: owner) else {
                throw PlanArchivePolicy.invalidSync
            }
        }
    }
}
