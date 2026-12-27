import Foundation
import IsleCore

/// Net changes between observed snapshots. A count change alone does not
/// establish which tasks changed status, especially if membership changed.
struct DossierHistoryDiff: Equatable, Sendable {
    let before: DossierHistorySnapshot
    let after: DossierHistorySnapshot
    let completed, pending, total, undated, overdue, milestones, moves: Int
    let membersChanged, contentChanged: Bool

    init(before: DossierHistorySnapshot, after: DossierHistorySnapshot) throws {
        try before.validate()
        try after.validate()
        guard before.scope == after.scope, before.date < after.date else {
            throw DossierHistoryPolicy.stale
        }

        self.before = before
        self.after = after
        completed = after.completed - before.completed
        pending = after.pending - before.pending
        total = after.total - before.total
        undated = after.undated - before.undated
        overdue = after.overdue - before.overdue
        milestones = after.milestones - before.milestones
        moves = after.moves - before.moves
        membersChanged = before.members != after.members
        contentChanged = before.content != after.content
    }
}
