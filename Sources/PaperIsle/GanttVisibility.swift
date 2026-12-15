import CoreFoundation
import Foundation
import IsleCore

/// Keep display preferences independent of the synced archive. An absent
/// project's ID still applies if it returns, never to a namesake.
struct GanttVisibility: Equatable, Sendable {
    static let storageKey = "PaperIsle.gantt.visibility"
    static let invalid = Problem("甘特图项目显示设置无效，请重置后再试。")
    static let full = Problem("最多可隐藏 \(PlanPolicy.maxPreferences) 个项目，请先恢复部分项目。")

    private enum Field: String, CaseIterable {
        case hidden, hideCompleted
    }

    // IDs are ASCII and never need escaping. Allow room for the surrounding
    // quotes, separators and both keys even at maximum count and ID length.
    private static let entryOverhead = 3, headerBytes = 64
    static let maxBytes = PlanPolicy.maxPreferences * (TaskLinkPolicy.maxID + entryOverhead) + headerBytes

    var hidden = Set<String>()
    var hideCompleted = false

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
