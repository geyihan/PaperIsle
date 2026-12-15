import CoreFoundation
import Foundation
import IsleCore

/// Keep display preferences independent of the synced archive. An absent
/// project's ID still applies if it returns, never to a namesake.
struct GanttVisibility: Equatable, Sendable {
    static let storageKey = "PaperIsle.gantt.visibility"
    static let invalid = Problem("甘特图项目显示设置无效，请重置后再试。")
    static let full = Problem("最多可隐藏 \(PlanPolicy.maxPreferences) 个项目，请先恢复部分项目。")
    static let stale = Problem("甘特图或显示设置已变化，请重新打开项目显示。")

    private enum Field: String, CaseIterable {
        case hidden, hideCompleted
    }

    // IDs are ASCII and never need escaping. Allow room for the surrounding
    // quotes, separators and both keys even at maximum count and ID length.
    private static let entryOverhead = 3, headerBytes = 64
    static let maxBytes = PlanPolicy.maxPreferences * (TaskLinkPolicy.maxID + entryOverhead) + headerBytes

    var hidden = Set<String>()
    var hideCompleted = false

    /// A sheet can show pending restorations as well as still-hidden rows.
    /// Repeating a batch must not change other IDs or automatic hiding.
    mutating func restore(_ ids: Set<String>, from listed: Set<String>) throws {
        guard !ids.isEmpty, listed.count <= PlanPolicy.maxPreferences,
              ids.count <= listed.count, ids.isSubset(of: listed),
              listed.allSatisfy(Self.canHide), hidden.isSubset(of: listed) else { throw Self.stale }
        hidden.subtract(ids)
    }

    /// Stored only by the open Gantt view. A no-op keeps the preceding undo.
    struct Change: Sendable {
        private let previous: String
        private let version: UUID
        let applied: String

        init?(previous: String, next: GanttVisibility, version: UUID) throws {
            guard try GanttVisibility.decode(previous) != next else { return nil }
            self.previous = previous
            self.version = version
            applied = try next.encoded()
        }

        func isCurrent(_ value: String, version: UUID) -> Bool {
            self.version == version && value == applied
        }

        func restore(_ value: String, version: UUID) throws -> String {
            guard isCurrent(value, version: version) else { throw GanttVisibility.stale }
            return previous
        }
    }

    static func canHide(_ id: String) -> Bool {
        TaskLinkPolicy.validID(id) && id != GanttProjection.unassignedKey(for: .omniFocus)
            && id != GanttProjection.unassignedKey(for: .local)
    }

    func hides(_ project: GanttProjection.Project) -> Bool {
        Self.canHide(project.id) && (hidden.contains(project.id) || (hideCompleted && project.allCompleted))
    }

    static func decode(_ text: String) throws -> Self {
        if text.isEmpty { return Self() }
        guard text.utf8.count <= maxBytes,
              let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              fields.count == Field.allCases.count,
              let ids = fields[Field.hidden.rawValue] as? [String],
              let completed = fields[Field.hideCompleted.rawValue] as? NSNumber,
              CFGetTypeID(completed) == CFBooleanGetTypeID() else { throw invalid }
        guard ids.count <= PlanPolicy.maxPreferences else { throw full }
        let unique = Set(ids)
        guard unique.count == ids.count, unique.allSatisfy(canHide) else { throw invalid }
        return Self(hidden: unique, hideCompleted: completed.boolValue)
    }

    func encoded() throws -> String {
        if hidden.isEmpty && !hideCompleted { return "" }
        guard hidden.count <= PlanPolicy.maxPreferences else { throw Self.full }
        guard hidden.allSatisfy(Self.canHide) else { throw Self.invalid }
        let fields: [String: Any] = [Field.hidden.rawValue: hidden.sorted(),
                                     Field.hideCompleted.rawValue: hideCompleted]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys),
              data.count <= Self.maxBytes else { throw Self.invalid }
        return String(decoding: data, as: UTF8.self)
    }
}
