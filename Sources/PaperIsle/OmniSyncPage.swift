import Foundation
import IsleCore

/// Cache one immutable revision per sheet. Searches never reopen an archive or
/// recompute a task's ancestors. A fresh batch may arrive after the plan commit.
struct OmniSyncPage: Sendable {
    typealias Changes = OmniSyncChanges
    enum Tab: String, Hashable, CaseIterable, Sendable {
        case changes = "最近变更", differences = "本机差异", conflicts = "排期冲突", missing = "当前失联"
    }

    struct Request: Hashable, Sendable {
        let revision: UUID
        let batch: UUID?
        let zone: TimeZone
        let tab: Tab
        let kind: Changes.Kind?
        let query: String
    }

    enum Row: Identifiable, Sendable {
        case change(Changes.Row), difference(OmniSyncComparison.Row)

        var id: String {
            switch self {
            case .change(let row): row.id
            case .difference(let row): row.id
            }
        }
        var itemID: UUID {
            switch self {
            case .change(let row): row.itemID
            case .difference(let row): row.itemID
            }
        }
        var title: String {
            switch self {
            case .change(let row): row.title
            case .difference(let row): row.title
            }
        }
        var project: String? {
            switch self {
            case .change(let row): row.project
            case .difference(let row): row.project
            }
        }
        var missing: Bool {
            if case .change(let row) = self { return row.kind == .missing }
            return false
        }
    }

    let request: Request
    let missing: [Changes.Row]
    let comparison: OmniSyncComparison
    let changes: Changes?
    let conflicts: [Changes.Row]
    let rows: [Row]

    func count(_ tab: Tab) -> Int {
        switch tab {
        case .changes: changes?.rows.count ?? .zero
        case .conflicts: conflicts.count
        case .differences: comparison.rows.count
        case .missing: missing.count
        }
    }

    init(_ input: Request, items: [PlanItem], catalog: OmniCatalog?, batch: OmniSyncActivity.Batch?,
         cache: Self?) throws {
        try Task.checkCancellation()
        guard input.batch == batch?.id else { throw PlanArchivePolicy.stale }
        let previous = cache?.request.revision == input.revision && cache?.request.zone == input.zone ? cache : nil
        missing = try previous?.missing ?? Changes.missing(in: items)
        comparison = try previous?.comparison ?? OmniSyncComparison(items: items, catalog: catalog)
        if let previous, previous.request.batch == input.batch {
            changes = previous.changes
            conflicts = previous.conflicts
        } else {
            changes = try batch?.changes.retainingMissing(missing)
            conflicts = changes?.rows.filter(\.scheduleConflict) ?? []
        }
        switch input.tab {
        case .differences:
            rows = try comparison.search(input.query).map(Row.difference)
        case .changes, .conflicts, .missing:
            let source = input.tab == .changes ? changes?.rows ?? [] : input.tab == .missing ? missing : conflicts
            rows = try Changes.search(input.query, in: source, kind: input.tab == .changes ? input.kind : nil)
                .map(Row.change)
        }
        try Task.checkCancellation()
        request = input
    }
}
