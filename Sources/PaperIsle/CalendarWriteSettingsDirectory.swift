import Foundation
import IsleCore

/// The reader's selections and colors never authorize destinations. Only
/// writable calendars discovered for this editor can be used for new rules.
struct CalendarWriteDirectory: Sendable {
    typealias Source = CalendarBusyFeed.Source
    typealias Project = CalendarTaskProjection.Project

    struct Choice: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
    }

    private enum Rule {
        static let calendarName = "日历名称"
        static let sourceName = "日历来源"
        static let invalid = Problem("无法核对日历或账号，请刷新日历列表。")
        static let unavailable = Problem("所选日历已失效或只读，请重新指定可写日历。")
        static let duplicate = Problem("该账号已有同名日历，请直接选择或更换名称。")
        static let full = Problem("日历列表达到上限，无法创建并核对新日历。")
        static let missing = Problem("请选择默认日历或为当前范围内的项目指定日历。")
        static let unique = 1
    }

    let targets: [Choice]
    let accounts: [Choice]
    let labels: [String: String]
    private let namesByAccount: [String: Set<String>]
    private let idsByName: [String: [String]]
    private let canAdd: Bool

    init(_ sources: [Source]) throws {
        var seen = Set<String>(), destinations = [String: String]()
        var names = [String: Set<String>](), ids = [String: [String]]()
        guard sources.count <= CalendarIntegration.UI.maxSources else { throw Rule.invalid }
        for source in sources {
            guard CalendarBusyFeed.Settings.valid(source.id), seen.insert(source.id).inserted else { throw Rule.invalid }
            try PlanPolicy.check(source.label, Rule.sourceName, limit: MeetingPolicy.fieldLimit)
            if let accountID = source.accountID, !CalendarBusyFeed.Settings.valid(accountID) { throw Rule.invalid }
            if let account = source.account {
                try PlanPolicy.check(account, Rule.sourceName, limit: MeetingPolicy.fieldLimit, empty: true)
            }
            guard let title = source.title else { continue }
            try PlanPolicy.check(title, Rule.calendarName, limit: MeetingPolicy.fieldLimit)
            let key = Organization.key(title)
            ids[key, default: []].append(source.id)
            if let accountID = source.accountID { names[accountID, default: []].insert(key) }
        }

        // Share ordinal labels with the read picker, including any read-only
        // siblings. Recheck the final label if a calendar uses our separator.
        var writableAccounts = [String: String]()
        for group in try CalendarReadAccount.groups(sources) {
            for row in group.rows where row.source.writable {
                destinations[row.id] = group.name + PlanCalendarLayout.separator + row.name
                if row.source.canCreate, let id = row.source.accountID, row.source.account?.isEmpty == false {
                    writableAccounts[id] = group.name
                }
            }
        }

        func choices(_ entries: [String: String]) throws -> [Choice] {
            let paths = Dictionary(grouping: entries.keys, by: { entries[$0] ?? "" })
            let suffix = try PlanProjectLabels.distinguish(paths)
            return entries.map { Choice(id: $0.key, label: $0.value + (suffix[$0.key] ?? "")) }
                .sorted {
                    let order = $0.label.localizedStandardCompare($1.label)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }
        }

        targets = try choices(destinations)
        accounts = try choices(writableAccounts)
        labels = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.label) })
        namesByAccount = names
        idsByName = ids
        canAdd = sources.count < CalendarIntegration.UI.maxSources
    }

    func checkedName(_ input: String, accountID: String) throws -> String {
        guard canAdd else { throw Rule.full }
        guard accounts.contains(where: { $0.id == accountID }) else { throw Rule.invalid }
        try PlanPolicy.checkInput(input, Rule.calendarName, limit: PlanPolicy.maxFacet)
        let name = input.clean
        try PlanPolicy.check(name, Rule.calendarName, limit: PlanPolicy.maxFacet)
        guard namesByAccount[accountID]?.contains(Organization.key(name)) != true else { throw Rule.duplicate }
        return name
    }

    /// Suggest only one-to-one matches. Existing explicit choices win; a
    /// read-only duplicate or duplicate leaf in another folder is ambiguous.
    func matching(_ projects: [Project], existing: [String: String]) -> [String: String] {
        let groups = Dictionary(grouping: projects, by: { Organization.key($0.name) })
        var result = [String: String]()
        for (name, rows) in groups where rows.count == Rule.unique {
            guard let project = rows.first, existing[project.id] == nil,
                  let ids = idsByName[name], ids.count == Rule.unique,
                  let id = ids.first, labels[id] != nil else { continue }
            result[project.id] = id
        }
        return result
    }

    func check(_ config: CalendarSyncConfig) throws {
        try config.validate()
        guard config.defaultCalendarID.map({ labels[$0] != nil }) != false,
              config.mappings.values.allSatisfy({ labels[$0] != nil }) else { throw Rule.unavailable }
    }

    /// Never replace a rule the user cannot inspect with a fallback destination.
    /// Temporary edits to a deselected source were not reviewed and must not take effect.
    func prepare(_ draft: CalendarSyncConfig, saved: CalendarSyncConfig, projects: [Project]) throws
        -> (config: CalendarSyncConfig, retained: Int) {
        let active = Set(projects.lazy.filter { draft.origins.contains($0.origin) }.map(\.id))
        var config = draft
        config.mappings = draft.mappings.filter { active.contains($0.key) }
        guard config.defaultCalendarID != nil || !config.mappings.isEmpty else { throw Rule.missing }
        try check(config)
        let inactive = saved.mappings.filter { !active.contains($0.key) }
        config.mappings.merge(inactive, uniquingKeysWith: { reviewed, _ in reviewed })
        try config.validate()
        return (config, inactive.count)
    }
}

/// A conservative disclosure of the rules being confirmed. This does not read
/// event titles or assume a remote record is unchanged. Only new events have a
/// date cutoff. A linked event can still move or receive a title after completion.
struct CalendarWriteScope: Sendable {
    struct Exposure: Equatable, Sendable {
        var new = Int.zero
        var linked = Int.zero
        var historical = Int.zero
        var moving = Int.zero
        var pending = Int.zero
    }

    private let snapshot: CalendarSyncStore.Snapshot
    let targets: [String: Exposure]

    init(projection: CalendarTaskProjection, items: [PlanItem], config: CalendarSyncConfig,
         directory: CalendarWriteDirectory, snapshot: CalendarSyncStore.Snapshot, day: Date) throws {
        try config.validate()
        try PlanPolicy.validateDate(day)
        let links = snapshot.value.links
        let history = try CalendarOccurrenceHistory(items: items, links: links)
        var result = [String: Exposure]()
        for row in projection.tasks.values {
            try Task.checkCancellation()
            let item = row.item
            guard !row.invalidTime, let id = row.calendarID else { continue }
            guard config.origins.contains(item.origin), directory.labels[id] != nil,
                  history.taskIDs.contains(item.id) else { throw CalendarSyncPolicy.changed }
            if let link = links[item.reviewIdentity] {
                guard link.status != .detached else { continue }
                guard link.taskID == item.id, link.origin == item.origin,
                      link.sourceHash == CalendarSyncLink.sourceHash(item) else { throw CalendarSyncPolicy.changed }
                guard let slot = row.interval ?? (item.status == .done ? link.interval : nil) else { continue }
                result[id, default: Exposure()].linked += 1
                if item.status == .done || slot.start < day || link.interval.start < day {
                    result[id, default: Exposure()].historical += 1
                }
                if link.calendarID != id { result[id, default: Exposure()].moving += 1 }
                if link.status == .pending { result[id, default: Exposure()].pending += 1 }
            } else {
                guard item.isUnfinished, let slot = row.interval, !config.automatic || slot.start >= day else { continue }
                guard history.removedLinks(for: item) == nil,
                      !history.hasUnclaimedEvent(for: item, at: slot.start) else { continue }
                result[id, default: Exposure()].new += 1
            }
        }
        self.snapshot = snapshot
        targets = result
    }

    func verify(_ current: CalendarSyncStore.Snapshot) throws {
        guard snapshot == current else { throw CalendarSyncPolicy.changed }
    }
}
