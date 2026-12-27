import Foundation
import IsleCore

/// Receipts belong to one occurrence and one explicitly selected waiting tag.
struct FollowUpKey: Codable, Hashable, Sendable {
    let task: UUID
    let occurrence: UUID
    let remote: String
    let tag: String

    init(_ item: PlanItem, rules: ActionRules) throws {
        guard item.origin == .omniFocus, !item.missing, item.status == .todo || item.status == .doing,
              let id = item.remoteID, let tag = rules.waitingTag, item.tags.contains(where: { $0.id == tag })
        else { throw OmniSafety.stale }
        task = item.id
        occurrence = item.reviewIdentity
        remote = id
        self.tag = tag
        try validate()
    }

    func validate() throws {
        guard [remote, tag].allSatisfy({ TaskLinkPolicy.validID($0) && !TaskLinkPolicy.isOccurrenceID($0) })
        else { throw PlanPolicy.invalid }
    }
}

struct FollowUpQueue: Sendable {
    enum Status: Int, CaseIterable, Sendable {
        case overdue, today, unknown, upcoming, replied
        var label: String {
            switch self {
            case .overdue: "已超期"
            case .today: "今天跟进"
            case .unknown: "日期未知"
            case .upcoming: "尚未到期"
            case .replied: "已收到回复"
            }
        }
    }

    struct Progress: Sendable {
        var workdays: Int?
        var lastContact: Date?
        var replied = false
    }

    struct Row: Identifiable, Sendable {
        let key: FollowUpKey
        let action: ActionSnapshot.Action
        let start: Date?
        let next: Date?
        let status: Status
        var id: UUID { key.task }
    }

    private struct Cycle: Hashable {
        let anchor: Date
        let days: Int
    }
    let rows: [Row]
    let counts: [Status: Int]

    func visible(_ status: Status?) -> ArraySlice<Row> {
        guard let status else { return rows[...] }
        let start = Status.allCases.prefix { $0 != status }.reduce(Int.zero) { $0 + (counts[$1] ?? .zero) }
        return rows[start..<(start + (counts[status] ?? .zero))]
    }

    init(snapshot: ActionSnapshot, catalog: OmniCatalog, allowed: Set<String>?,
         origins: [String: AwaitJournal.Origin], calendar: Calendar = PlanPolicy.calendar,
         progress: (FollowUpKey) -> Progress = { _ in .init() }) throws {
        var values = [Row]()
        var counts = [Status: Int]()
        var cycles = [Cycle: Date]()
        let today = calendar.startOfDay(for: snapshot.now)
        for id in snapshot.ordered {
            try Task.checkCancellation()
            guard let action = snapshot.actions[id], action.state == .waiting,
                  let remote = action.item.remoteID, ExistingTaskLink.isCurrent(remote, catalog: catalog)
            else { continue }
            if let allowed, action.item.project.map({ allowed.contains($0.id) }) != true { continue }
            let key = try FollowUpKey(action.item, rules: snapshot.rules)
            let local = progress(key)
            let days = local.workdays ?? snapshot.rules.followDays
            guard ActionRules.Limits.follow.contains(days) else { throw PlanPolicy.invalid }
            // A series cannot inherit a pre-existing one-off "complete and wait" receipt.
            let start = catalog.completionStates?[remote]?.repeating == false && key.task == key.occurrence
                ? origins[remote]?.started : nil
            var next = action.deferDate
            if let anchor = local.lastContact ?? start,
               local.lastContact != nil || local.workdays != nil || next == nil {
                // Reuse exact instants only, preserving local time and DST.
                // An unrepresentable next date must not hide other projects.
                let key = Cycle(anchor: anchor, days: days)
                if let cycle = cycles[key] ?? (try? AwaitRecord.followDate(from: anchor, days: days, calendar: calendar)) {
                    cycles[key] = cycle
                    next = max(cycle, next ?? cycle)
                } else { next = nil }
            }
            try PlanPolicy.validateDate(next)
            let state: Status
            if local.replied { state = .replied }
            else if let next {
                if next < today { state = .overdue }
                else { state = calendar.isDate(next, inSameDayAs: today) ? .today : .upcoming }
            } else { state = .unknown }
            counts[state, default: .zero] += 1
            values.append(.init(key: key, action: action, start: start, next: next, status: state))
        }
        try Task.checkCancellation()
        rows = values.sorted {
            if $0.status != $1.status { return $0.status.rawValue < $1.status.rawValue }
            return ($0.next ?? .distantFuture) < ($1.next ?? .distantFuture)
        }
        self.counts = counts
    }
}
