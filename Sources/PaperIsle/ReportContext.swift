import Foundation
import CryptoKit
import IsleCore

/// A saved scope never inherits a new mount or falls back to all customers.
struct ReportContext: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case day, week, project, month, quarter, retrospective }
    let kind: Kind
    let date: Date
    let filter: OmniTodayIndex.Filter
    var folders: Set<String>?
    var zone = TimeZone.current.identifier

    func validate() throws {
        try PlanPolicy.validateDate(date)
        guard let tz = TimeZone(identifier: zone) else { throw PlanPolicy.invalid }
        var cal = PlanPolicy.calendar
        cal.timeZone = tz
        guard cal.startOfDay(for: date) == date,
              kind == .week || kind == .month || kind == .quarter || folders == nil,
              kind != .retrospective || filter == .init(),
              kind != .week || cal.component(.weekday, from: date) == PlanPolicy.monday,
              kind != .project || (filter.projectID != nil && filter.query.isEmpty && filter.tag == .all) else { throw PlanPolicy.invalid }
        if let unit = kind.periodUnit {
            let interval = try ReportPeriod(unit: unit, focus: date, now: date, zone: tz)
            guard interval.start == date else { throw ReportPolicy.invalid }
        }
        try WorkWeekInput.validate(filter, reportFolders: folders)
    }
}

struct ReportSourceStamp: Codable, Equatable, Sendable {
    let plan: Data
    var links: Data?
    var libraries: [UUID: Data] = [:]
    // Includes references to offline libraries. nil retains the conservative
    // all-mount check for drafts written before the narrowed scope was known.
    private(set) var scope: Set<UUID>?

    func restricted(to ids: Set<UUID>?) -> Self {
        guard links != nil, let ids else { return self }
        var result = self
        let relevant = scope?.intersection(ids) ?? ids
        result.scope = relevant
        result.libraries = libraries.filter { relevant.contains($0.key) }
        return result
    }

    static func digest(_ bytes: Data?) -> Data {
        Data(SHA256.hash(data: bytes ?? Data()))
    }

    static func stamp(_ shelf: Shelf) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var value = try encoder.encode(shelf.mount)
        value.append(contentsOf: shelf.library.revision.uuidString.utf8)
        return digest(value)
    }

    @MainActor static func capture(store: PlanStore, shelves: [Shelf]) -> Self {
        var stamp = Self(plan: store.reportDigest, links: store.taskLinks.reportDigest)
        for shelf in shelves {
            // An unencodable or duplicate mount must never match an active source.
            stamp.libraries[shelf.id] = stamp.libraries[shelf.id] == nil
                ? ((try? Self.stamp(shelf)) ?? Data()) : Data()
        }
        return stamp
    }

    func usingLinks(_ enabled: Bool) -> Self {
        enabled ? self : Self(plan: plan)
    }

    func validate() throws {
        guard plan.count == SHA256.byteCount,
              links.map({ $0.count == SHA256.byteCount }) ?? libraries.isEmpty,
              scope.map({ links != nil && $0.count <= MaterialPolicy.total &&
                  $0.isSuperset(of: libraries.keys) }) ?? true,
              libraries.count <= MaterialPolicy.total,
              libraries.values.allSatisfy({ $0.count == SHA256.byteCount }) else { throw PlanPolicy.invalid }
    }

    @MainActor func check(store: PlanStore, shelves: [Shelf]) throws {
        try validate()
        try store.checkRevision(store.generation)
        guard plan == store.reportDigest else { throw PlanReport.Format.stale }
        if let links {
            try store.taskLinks.checkRevision()
            guard links == store.taskLinks.reportDigest else { throw PlanReport.Format.stale }
            let relevant = scope.map { ids in shelves.filter { ids.contains($0.id) } } ?? shelves
            guard relevant.count == libraries.count else { throw ExistingTaskLink.staleDocument }
            var remaining = libraries
            for shelf in relevant {
                guard let expected = remaining.removeValue(forKey: shelf.id),
                      try expected == Self.stamp(shelf) else {
                    throw ExistingTaskLink.staleDocument
                }
            }
            guard remaining.isEmpty else { throw ExistingTaskLink.staleDocument }
        }
    }
}
