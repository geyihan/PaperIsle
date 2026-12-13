import Foundation
import IsleCore

/// Index once per view snapshot, including children hidden by a search or a filter.
/// The write path evaluates the same rules against the current archive again.
struct OmniCompletionAccess {
    enum Marker: String {
        case group = "父任务"
        case repeating = "重复"
        case repeatingGroup = "重复父任务"
        case past = "历史实例"
    }

    static let disabled = Self(enabled: false, catalog: nil)
    static let saving = "正在同步完成状态到 OmniFocus…"
    static let finished = "已完成并同步到 OmniFocus。"
    static let reopened = "已重新打开并同步到 OmniFocus。"
    private static let finish = "标为完成并同步到 OmniFocus"
    private static let reopen = "重新打开并同步到 OmniFocus"
    private static let finishGroup = "在 OmniFocus 完成父任务，包含未完成的子任务"
    private static let reopenGroup = "在 OmniFocus 重开父任务，恢复子任务原有状态"
    private static let finishOnce = "在 OmniFocus 仅完成本次重复"
    private static let finishGroupOnce = "在 OmniFocus 仅完成本次重复，包含未完成的子任务"
    static let history = Problem("重复任务的历史实例只供查看。")
    private static let closedParent = Problem("上级任务已完成或已放弃，请先恢复上级任务。")
    private static let completedSeries = Problem("重复任务已完成，请在 OmniFocus 中核对后续安排。")
    private let enabled: Bool
    private let ready: Bool
    private let tasks: Set<String>
    private let groups: Set<String>
    private let protected: Set<String>
    private let states: [String: OmniCatalog.CompletionState]?
    private let historical: Set<String>
    private let parentClosed: Set<String>
    private let series: Set<String>
    let pending: UUID?

    init(enabled: Bool, catalog: OmniCatalog?, pending: UUID? = nil, requiresRefresh: Bool = false,
         items: [PlanItem] = []) {
        self.enabled = enabled
        self.pending = pending
        ready = !requiresRefresh && catalog?.supportsWriting == true
        tasks = Set(catalog?.taskIDs ?? [])
        protected = catalog?.displayOnly ?? []
        states = catalog?.completionStates
        var children = [String: [String]]()
        for (child, parent) in catalog?.parents ?? [:] { children[parent, default: []].append(child) }
        groups = Set(children.keys)

        // A filtered row can hide every ancestor. Derive inherited restrictions
        // from the full snapshot, without relying on visible rows or task order.
        func descendants(of roots: Set<String>) -> Set<String> {
            var result = Set<String>()
            var remaining = Array(roots)
            while let parent = remaining.popLast() {
                for child in children[parent] ?? [] where result.insert(child).inserted {
                    remaining.append(child)
                }
            }
            return result
        }
        let past = tasks.filter { [states] id in
            states?[id]?.past == true || TaskLinkPolicy.isOccurrenceID(id)
        }
        let repeating = Set((states ?? [:]).compactMap { $0.value.repeating ? $0.key : nil })
        historical = past.union(descendants(of: past))
        series = repeating.union(descendants(of: repeating))
        let closed = items.compactMap { item -> String? in
            guard item.origin == .omniFocus, !item.missing,
                  item.status == .done || item.status == .cancelled else { return nil }
            return item.remoteID
        }
        parentClosed = descendants(of: Set(closed))
    }

    func isHistorical(_ id: String) -> Bool { historical.contains(id) }
    func belongsToSeries(_ id: String) -> Bool { series.contains(id) }

    func marker(_ item: PlanItem) -> Marker? {
        guard enabled, item.origin == .omniFocus, !item.missing, let id = item.remoteID else { return nil }
        if isHistorical(id) { return .past }
        let group = groups.contains(id)
        if states?[id]?.repeating == true { return group ? .repeatingGroup : .repeating }
        return group ? .group : nil
    }

    func restriction(_ item: PlanItem) -> Problem? {
        guard enabled else { return ExtensionPreferences.unavailable }
        guard pending == nil else { return OmniWritePolicy.busy }
        guard ready else { return OmniWritePolicy.refresh }
        guard item.origin == .omniFocus, !item.missing, item.status != .cancelled,
              let id = item.remoteID, TaskLinkPolicy.validID(id), tasks.contains(id) else {
            return OmniWritePolicy.unavailable
        }
        if (groups.contains(id) || states != nil) && states?[id] == nil { return OmniWritePolicy.refresh }
        if isHistorical(id) { return Self.history }
        if parentClosed.contains(id) { return Self.closedParent }
        if states?[id]?.repeating == true, item.status == .done { return Self.completedSeries }
        if protected.contains(id) { return OmniWritePolicy.protectedTitle }
        return nil
    }

    func allows(_ item: PlanItem) -> Bool { restriction(item) == nil }

    func hint(_ item: PlanItem) -> String {
        if pending == item.id { return Self.saving }
        if let reason = restriction(item) { return reason.message }
        switch marker(item) {
        case .group: return item.status == .done ? Self.reopenGroup : Self.finishGroup
        case .repeating: return Self.finishOnce
        case .repeatingGroup: return Self.finishGroupOnce
        case .past: return Self.history.message
        case nil: return item.status == .done ? Self.reopen : Self.finish
        }
    }
}
