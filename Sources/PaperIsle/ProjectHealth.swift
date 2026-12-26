import Foundation
import IsleCore
import Observation
import OSLog

enum HealthSignal: String, Sendable, Hashable {
    case noNext = "缺少下一步", stalled = "近期没有完成记录", insufficient = "记录不足"
    case waiting = "全部等待", blocked = "全部受阻", deferred = "尚未解冻"
    case due = "截止风险", idle = "长期无更新", moved = "反复改期"
}

extension ActionSnapshot {
    func health(_ row: ProjectActivity, calendar: Calendar = PlanPolicy.calendar) -> [HealthSignal] {
        guard row.project.status == .active else { return [] }
        var signals = [HealthSignal]()
        let states = row.open.compactMap { actions[$0]?.state }
        let unknown = states.contains(.unknown) || states.count != row.open.count
        if !unknown && row.available.isEmpty {
            if !states.isEmpty && states.allSatisfy({ $0 == .waiting }) { signals.append(.waiting) }
            else if !states.isEmpty && states.allSatisfy({ $0 == .blocked }) { signals.append(.blocked) }
            else if row.project.deferDate.map({ $0 > now }) == true ||
                        (!states.isEmpty && states.allSatisfy({ $0 == .deferred })) { signals.append(.deferred) }
            else { signals.append(.noNext) }
        }
        if let due = row.project.dueDate, !states.isEmpty,
           let until = calendar.date(byAdding: .hour, value: ActionRules.Limits.hours, to: now),
           due <= until { signals.append(.due) }
        if unknown || row.unknownCompletion || (row.project.addedAt == nil && row.latest == nil) {
            signals.append(.insufficient)
        } else if let cutoff = calendar.date(byAdding: .day, value: -rules.stalled, to: now),
                  let last = [row.latest, row.project.addedAt].compactMap({ $0 }).max(),
                  last <= cutoff && !signals.contains(.deferred) &&
                  (row.project.deferDate.map { $0 <= now } ?? true) {
            signals.append(.stalled)
        }
        return signals
    }

    func backlog(_ action: Action) -> [HealthSignal] {
        guard action.state == .ready else { return [] }
        var result = [HealthSignal]()
        if let last = [action.modified, action.added, action.item.moves.last?.at].compactMap({ $0 }).max(),
           let cutoff = PlanPolicy.calendar.date(byAdding: .day, value: -rules.backlog, to: now),
           last <= cutoff { result.append(.idle) }
        if action.moves >= rules.churn { result.append(.moved) }
        return result
    }

    func followUps(allowed: Set<String>?) -> [Action] {
        ordered.compactMap { actions[$0] }.filter {
            guard $0.state == .waiting else { return false }
            if let allowed { return $0.item.project.map { allowed.contains($0.id) } ?? false }
            return true
        }.sorted { ($0.deferDate ?? .distantFuture) < ($1.deferDate ?? .distantFuture) }
    }
}

/// Local preferences never carry document titles or executable requests.
@MainActor @Observable final class ActionPreferences {
    enum Policy: LocalArchivePolicy {
        static let file = "action-preferences.json"
        static let maxBytes = 256 * 1_024
        static let unavailable = Problem("本机聚焦和等待设置无法读取或保存，原文件已保留。")
        static let stale = Problem("另一窗口已更新聚焦和等待设置，请重新打开。")
    }
    struct Values: Codable, Equatable, Sendable {
        var rules = ActionRules()
        var date: Date?
        var focus = Set<UUID>(), ignored = Set<UUID>()
        func validate() throws {
            try rules.validate()
            try PlanPolicy.validateDate(date)
            guard focus.isDisjoint(with: ignored), focus.count <= ActionRules.Limits.count.upperBound,
                  ignored.count <= PlanPolicy.maxPreferences, date != nil || (focus.isEmpty && ignored.isEmpty)
            else { throw Policy.unavailable }
        }
    }

    private(set) var values = Values()
    private(set) var problem: String?
    private var baseline: Data?
    let home: URL
    init(home: URL) {
        self.home = home
        reload()
    }
    func reload() {
        do {
            let bytes = try LocalArchiveFile<Policy>(home: home).read()
            let result = try bytes.map { try JSONDecoder().decode(Values.self, from: $0) } ?? Values()
            try result.validate()
            baseline = bytes
            values = result
            problem = nil
        } catch { problem = Policy.unavailable.message }
    }

    func checkRevision() throws {
        guard problem == nil, try LocalArchiveFile<Policy>(home: home).read() == baseline
        else { throw Policy.stale }
    }
    func save(_ next: Values) throws {
        guard problem == nil else { throw Policy.unavailable }
        try next.validate()
        let data = try JSONEncoder().encode(next)
        do { try LocalArchiveFile<Policy>(home: home).publish(data, replacing: baseline) }
        catch { reload(); throw error }
        baseline = data
        values = next
        OmniWritePolicy.log.info("Local action preferences saved")
    }
}
