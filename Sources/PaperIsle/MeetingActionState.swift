import Foundation
import IsleCore
import OSLog

/// One read-only projection of the same plan and source edition as the reconciliation rows.
struct MeetingActionState: Equatable, Sendable {
    let label: String
    let desiredChecked: Bool?

    private enum Status: String {
        case open = "未完成", done = "已完成", reopened = "已重开", dropped = "已放弃"
        case missing = "失联", review = "待核对", restricted = "受限"
        case changed = "关联已变更或历史实例", history = "历史实例"
        case inherited = "可能继承完成", recurring = "重复实例待核对"

        func state(_ desired: Bool? = nil) -> MeetingActionState {
            MeetingActionState(label: rawValue, desiredChecked: desired)
        }
    }

    static func all(rows: [MeetingReconciliation.Row], items: [PlanItem],
                    catalog: OmniCatalog?) throws -> [UUID: Self] {
        try Task.checkCancellation()
        guard rows.count <= MeetingActionLedgerPolicy.maxEntries else { throw MeetingActionLedgerPolicy.full }
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try catalog?.validate(items: items)
        try LocalTaskTree.check(items)
        var instances = [UUID: Int](), ids = Set<UUID>(), remote = Set<String>()
        var closed = Set<String>(), series = WeekIdentities.series(in: items)
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            try item.validate()
            guard ids.insert(item.id).inserted, instances.updateValue(index, forKey: item.reviewIdentity) == nil
            else { throw PlanArchivePolicy.invalidSync }
            if let id = item.remoteID {
                guard remote.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
                let availability = catalog?.taskMeta?[id]?.availability
                if item.status == .done || item.status == .cancelled || availability == .completed ||
                    availability == .dropped { closed.insert(id) }
                if item.reviewID != nil { series.insert(id) }
            }
        }
        let projects = Dictionary(uniqueKeysWithValues: (catalog?.projects ?? []).map { ($0.id, $0) })

        // The reader folds effective completion into the same date as an explicit
        // completion. Any closed ancestor makes that date insufficient evidence.
        // Catalog validation bounds each path by PlanPolicy.maxDepth.
        func restriction(_ item: PlanItem) -> Status? {
            guard let catalog, let id = item.remoteID, let states = catalog.completionStates else { return .review }
            guard ExistingTaskLink.isCurrent(id, catalog: catalog) else { return .history }
            if item.status == .cancelled { return .dropped }
            guard item.status == .done || (item.status == .todo && !closed.contains(id)) else { return .review }
            // Older snapshots can lack availability. Where both observations
            // exist, neither one may overrule conflicting completion evidence.
            if let availability = catalog.taskMeta?[id]?.availability,
               availability == .dropped || (availability == .completed) != (item.status == .done) {
                return .review
            }
            let inherited: Status = item.status == .done ? .inherited : .review
            if let projectID = item.project?.id {
                guard let project = projects[projectID], let status = project.status else { return .review }
                if status == .done || status == .dropped { return inherited }
                guard let repeating = project.repeating else { return .review }
                if repeating { return .recurring }
            }
            var cursor: String? = id
            while let key = cursor {
                guard let state = states[key] else { return .review }
                if state.repeating || series.contains(key) { return .recurring }
                if key != id, closed.contains(key) { return inherited }
                cursor = catalog.parents[key]
            }
            return nil
        }

        func resolve(_ row: MeetingReconciliation.Row) -> Self {
            switch row.status {
            case .missing: return Status.missing.state()
            case .restricted: return Status.restricted.state()
            case .replaced: return Status.changed.state()
            case .claimable, .moved, .pending, .unsynced, .orphaned: return Status.review.state()
            case .bound: break
            }
            guard let instance = row.instance, let index = instances[instance] else { return Status.changed.state() }
            let item = items[index]
            guard item.origin == (row.remote ? .omniFocus : .local) else { return Status.changed.state() }
            if item.missing { return Status.missing.state() }
            if row.remote, let reason = restriction(item) { return reason.state() }
            if item.status == .cancelled { return Status.dropped.state() }
            let done = item.status == .done
            guard !done || item.completed != nil else { return Status.review.state() }
            let status: Status = done ? .done : .open
            guard case let .exact(source) = row.location, source.id == row.line, source.checked != done
            else { return status.state() }
            return (done ? Status.done : .reopened).state(done)
        }

        var results = [UUID: Self]()
        for row in rows {
            try Task.checkCancellation()
            guard results.updateValue(resolve(row), forKey: row.id) == nil else { throw MeetingActionLedgerPolicy.duplicate }
        }
        MeetingPolicy.log.debug("Resolved meeting action states, count \(results.count, privacy: .public)")
        return results
    }
}
