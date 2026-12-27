import Foundation
import IsleCore
import OSLog

/// One local revision against its last committed import. Only these three
/// fields can override the host value without changing the external task.
struct OmniSyncComparison: Sendable {
    private enum Labels {
        static let query = "同步搜索词"
        static let separator = " · "
        static let unset = "未设置", unknown = "未知"
        static let date = Desktop.dateFormat.year()
        static func minutes(_ value: Int) -> String { "\(value) 分钟" }
        static func pair(_ field: String, _ local: String, _ external: String) -> String {
            "\(field)  本机 \(local)  ·  OmniFocus \(external)"
        }
    }

    struct Row: Identifiable, Sendable, Equatable {
        private enum Field: String, Sendable {
            case day = "计划日", clock = "计划时刻", estimate = "预计时长"
        }
        private enum Value: Sendable, Equatable {
            case day(Date), clock(PlanClock), minutes(Int), unset, unknown

            var label: String {
                switch self {
                case .day(let day): day.formatted(Labels.date)
                case .clock(let clock): clock.label
                case .minutes(let minutes): Labels.minutes(minutes)
                case .unset: Labels.unset
                case .unknown: Labels.unknown
                }
            }
        }
        private struct Pair: Sendable, Equatable {
            let field: Field
            let local: Value
            let external: Value
            var comparable: Bool { local != .unknown && external != .unknown }
        }

        let id: String
        let itemID: UUID
        let title: String
        let project: String?
        private let pairs: [Pair]

        var summary: String {
            pairs.compactMap { $0.comparable ? $0.field.rawValue : nil }
                .joined(separator: Labels.separator)
        }
        var details: [String] {
            pairs.map { Labels.pair($0.field.rawValue, $0.local.label, $0.external.label) }
        }

        fileprivate init?(id: String, item: PlanItem, catalog: OmniCatalog?, calendar: Calendar) {
            var pairs = [Pair]()
            func compare(_ field: Field, _ local: Value, _ external: Value) {
                if local != external { pairs.append(Pair(field: field, local: local, external: external)) }
            }

            // A day saved before a time-zone change may no longer be the
            // beginning of a day here. Rounding it could invent an override.
            func civilDay(_ date: Date) -> Value {
                calendar.startOfDay(for: date) == date ? .day(date) : .unknown
            }
            let local = item.planned.map(civilDay) ?? .unset
            let instant = catalog?.plannedDates?[id]
            let hasPlanField = catalog?.plannedDates != nil && catalog?.capabilities?.planned == true
            var remote = item.remotePlan.map(civilDay) ?? (hasPlanField ? .unset : .unknown)
            if catalog?.capabilities?.planned == false ||
                instant.map({ calendar.startOfDay(for: $0) != item.remotePlan }) == true {
                remote = .unknown
            }
            if item.planned != item.remotePlan { compare(.day, local, remote) }
            // A missing local time/estimate means “use the host value”.
            // Never substitute a parent's schedule or the capacity default.
            if let clock = item.plannedClock {
                var external: Value = .unknown
                if case .day = remote, let instant,
                   let exact = PlanClock(date: instant, in: calendar.timeZone) {
                    external = .clock(exact)
                } else if remote == .unset {
                    external = .unset
                }
                compare(.clock, local == .unknown ? .unknown : .clock(clock), external)
            }
            if let minutes = item.estimatedMinutes {
                let external = catalog?.taskMeta?[id].map { $0.estimatedMinutes.map(Value.minutes) ?? .unset }
                compare(.estimate, .minutes(minutes), external ?? .unknown)
            }
            // Unknown fields may clarify an actual difference, but never
            // produce a difference by themselves.
            guard pairs.contains(where: \.comparable) else { return nil }
            self.id = id
            itemID = item.id
            title = item.title
            project = item.project?.fullName
            self.pairs = pairs
        }
    }

    let rows: [Row]

    init(items: [PlanItem], catalog: OmniCatalog?) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var ids = Set<UUID>(), remoteIDs = Set<String>(), live = Int.zero
        for item in items {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            guard item.origin == .omniFocus else { continue }
            guard let id = item.remoteID, TaskLinkPolicy.validID(id), remoteIDs.insert(id).inserted,
                  item.tags.count <= PlanPolicy.maxTags else {
                throw PlanArchivePolicy.invalidSync
            }
            guard !item.missing else { continue }
            live += 1
            guard live <= PlanPolicy.maxRemote else { throw PlanArchivePolicy.full }
            try PlanPolicy.check(item.title, OmniSyncChanges.Field.title.label, limit: PlanPolicy.maxTitle)
            try item.project?.validate()
            try PlanPolicy.validateDate(item.planned)
            try PlanPolicy.validateDate(item.remotePlan)
            if let clock = item.plannedClock {
                guard item.planned != nil else { throw PlanPolicy.invalid }
                try clock.validate()
            }
            if let minutes = item.estimatedMinutes, !PlanCapacitySettings.estimatedRange.contains(minutes) {
                throw PlanPolicy.invalid
            }
        }
        try catalog?.validate(items: items)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .current
        var rows = [Row]()
        for item in items where item.origin == .omniFocus && !item.missing {
            try Task.checkCancellation()
            guard let id = item.remoteID, ExistingTaskLink.isCurrent(id, catalog: catalog),
                  let row = Row(id: id, item: item, catalog: catalog, calendar: calendar) else { continue }
            rows.append(row)
        }
        self.rows = rows
        PlanArchivePolicy.log.debug("Compared local OmniFocus overrides, differences \(rows.count, privacy: .public)")
    }

    func search(_ query: String) throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Labels.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        guard !term.isEmpty else { return rows }
        return try rows.filter { row in
            try Task.checkCancellation()
            return row.title.localizedCaseInsensitiveContains(term)
                || row.project?.localizedCaseInsensitiveContains(term) == true
        }
    }
}
