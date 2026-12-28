import Foundation
import IsleCore

/// Snapshot only the tasks shown by the initiating view. Availability is checked
/// against the entire store, never just this list. A draft does not own any work logs.
struct SmartBatchInput: Identifiable, Sendable {
    enum Source: String, Sendable {
        case backlog = "批量智能排期"
        case evening = "智能顺延"
    }

    let id = UUID()
    let zone = TimeZone.current
    let source: Source
    let day: Date
    let version: UUID
    let omniEnabled: Bool
    let items: [PlanItem]
    let remoteIDs: Set<UUID>

    init(source: Source, day: Date, version: UUID, omniEnabled: Bool, items: [PlanItem]) {
        self.source = source
        self.day = day
        self.version = version
        self.omniEnabled = omniEnabled
        self.items = items
        self.remoteIDs = Set(items.lazy.filter { $0.origin == .omniFocus }.map(\.id))
    }

    static func movable(_ item: PlanItem) -> Bool {
        item.isUnfinished && item.scheduleParts == nil && item.schedulePinned != true
    }
}

struct SmartBatchPanelDraft: Equatable, Sendable {
    private static let digits = String(PlanCapacitySettings.estimatedRange.upperBound).count
    static let invalid = Problem("本次时长须填写正整数分钟，不能超过任务估时或允许的时长上限。")
    private(set) var selected: Set<UUID>
    // Missing means use the saved estimate/default. Empty means an incomplete edit.
    var durations = [UUID: String]()
    var weekends = false

    init(items: [PlanItem]) {
        selected = items.count <= SmartBatchRequest.maximumCount ? Set(items.map(\.id)) : []
    }

    mutating func select(_ id: UUID, checked: Bool) {
        if !checked {
            selected.remove(id)
            durations.removeValue(forKey: id)
        } else if selected.count < SmartBatchRequest.maximumCount {
            selected.insert(id)
        }
    }

    /// A suggestion is only used after the person chooses to edit this
    /// reservation. Actual effort never implicitly completes or shortens a task.
    static func suggestion(for item: PlanItem, fallback: Int) -> Int {
        guard let estimate = item.estimatedMinutes,
              PlanCapacitySettings.estimatedRange.contains(estimate) else { return fallback }
        let spent = item.actualSeconds / PlanWorkPolicy.secondsPerMinute
        return spent < estimate ? estimate - spent : estimate
    }

    static func minutes(_ text: String, for item: PlanItem) -> Int? {
        guard item.origin != .omniFocus, SmartBatchInput.movable(item),
              text.utf8.count <= digits, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(text), PlanCapacitySettings.estimatedRange.contains(value),
              value <= (item.estimatedMinutes ?? PlanCapacitySettings.estimatedRange.upperBound) else { return nil }
        return value
    }

    func request(for input: SmartBatchInput) throws -> SmartBatchRequest {
        guard input.zone == .current, !selected.isEmpty, selected.count <= SmartBatchRequest.maximumCount,
              input.items.count <= PlanPolicy.maxItems, durations.keys.allSatisfy(selected.contains) else {
            throw PlanArchivePolicy.stale
        }
        var remaining = selected
        var minutes = [UUID: Int]()
        for item in input.items where selected.contains(item.id) {
            try Task.checkCancellation()
            try item.validate()
            guard remaining.remove(item.id) != nil, SmartBatchInput.movable(item) else { throw PlanArchivePolicy.stale }
            if let text = durations[item.id] {
                guard let value = Self.minutes(text, for: item) else { throw Self.invalid }
                minutes[item.id] = value
            }
        }
        guard remaining.isEmpty else { throw PlanArchivePolicy.stale }
        return SmartBatchRequest(day: input.day, version: input.version, selected: selected, minutes: minutes)
    }
}
