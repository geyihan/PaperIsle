import Foundation
import IsleCore

/// The same source may be tracked for one task and untracked for another.
/// Present a single row, preserving a change even when another link is current.
struct BriefingMaterials: Sendable {
    struct Row: Identifiable, Sendable {
        let key: EntryKey
        let title: String
        let state: MaterialReviewPage.State
        let accessible: Bool
        var id: EntryKey { key }
    }

    private static let unavailable = "资料不可用"
    private static let order: [MaterialReviewPage.State] = [.changed, .unavailable, .limited, .untracked, .current]
    let rows: [Row]

    init(page: MaterialReviewPage, projectIDs: Set<String>, excluding: Set<EntryKey> = []) throws {
        try Task.checkCancellation()
        guard projectIDs.count <= OmniCatalog.maxProjects, projectIDs.allSatisfy(TaskLinkPolicy.validID)
        else { throw PlanPolicy.invalid }
        var keys = [EntryKey](), states = [EntryKey: MaterialReviewPage.State]()
        for row in page.rows {
            try Task.checkCancellation()
            let key = row.id.key
            guard !excluding.contains(key) else { continue }
            switch row.id.owner {
            case .project(let id):
                guard projectIDs.contains(id) else { continue }
            case .task:
                guard let id = page.index.task(row.id.owner)?.project?.id, projectIDs.contains(id) else { continue }
            }
            if let previous = states[key] {
                guard let first = Self.order.firstIndex(of: previous), let next = Self.order.firstIndex(of: row.state)
                else { throw MaterialReviewPolicy.stale }
                if next >= first { continue }
            } else { keys.append(key) }
            states[key] = row.state
        }
        rows = try keys.map { key in
            try Task.checkCancellation()
            guard let state = states[key], state != .unavailable, let entry = page.index.entries[key]
            else { return Row(key: key, title: Self.unavailable, state: .unavailable, accessible: false) }
            return Row(key: key, title: entry.doc.title, state: state, accessible: true)
        }
    }
}
