import Foundation

/// Display-only ordering across the planner. Manual order remains the persisted
/// archive order and is the only mode that permits drag reordering.
enum TaskBoardSortPreset: String, CaseIterable, Identifiable, Sendable {
    case manual = "手动"
    case title = "标题"
    case estimate = "估时"
    case planned = "排期"
    case deadline = "截止日"
    case project = "项目"
    case longest = "长任务优先"

    struct Key: Sendable {
        let title: String
        let planned: Date?
        let deadline: Date?
        let estimate: Int?
        let project: String?
    }

    var id: Self { self }

    static func resolve(_ raw: String) -> Self {
        Self(rawValue: raw) ?? .manual
    }

    func ordered<Element>(_ values: [Element], key: (Element) -> Key) -> [Element] {
        guard self != .manual else { return values }
        return values.enumerated()
            .map { (index: $0.offset, value: $0.element, key: key($0.element)) }
            .sorted { lhs, rhs in
                let primary = comparePrimary(lhs.key, rhs.key)
                if primary != .orderedSame {
                    return primary == .orderedAscending
                }
                if self != .title {
                    let titleOrder = lhs.key.title.localizedStandardCompare(rhs.key.title)
                    if titleOrder != .orderedSame {
                        return titleOrder == .orderedAscending
                    }
                }
                return lhs.index < rhs.index
            }
            .map { $0.value }
    }

    private func comparePrimary(_ lhs: Key, _ rhs: Key) -> ComparisonResult {
        switch self {
        case .manual:
            return .orderedSame
        case .title:
            return lhs.title.localizedStandardCompare(rhs.title)
        case .estimate, .longest:
            let ascending = self == .estimate
            return Self.compareOptional(
                Self.positiveEstimate(lhs.estimate),
                Self.positiveEstimate(rhs.estimate)
            ) { Self.compareComparable($0, $1, ascending: ascending) }
        case .planned:
            return Self.compareOptional(
                Self.finiteDate(lhs.planned),
                Self.finiteDate(rhs.planned)
            ) { Self.compareComparable($0, $1) }
        case .deadline:
            return Self.compareOptional(
                Self.finiteDate(lhs.deadline),
                Self.finiteDate(rhs.deadline)
            ) { Self.compareComparable($0, $1) }
        case .project:
            return Self.compareOptional(
                Self.nonEmptyProject(lhs.project),
                Self.nonEmptyProject(rhs.project)
            ) { $0.localizedStandardCompare($1) }
        }
    }

    private static func compareOptional<T>(
        _ lhs: T?,
        _ rhs: T?,
        by compare: (T, T) -> ComparisonResult
    ) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (l?, r?):
            return compare(l, r)
        case (_?, nil):
            return .orderedAscending
        case (nil, _?):
            return .orderedDescending
        case (nil, nil):
            return .orderedSame
        }
    }

    private static func compareComparable<T: Comparable>(
        _ lhs: T,
        _ rhs: T,
        ascending: Bool = true
    ) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return (ascending ? lhs < rhs : lhs > rhs) ? .orderedAscending : .orderedDescending
    }

    private static func positiveEstimate(_ estimate: Int?) -> Int? {
        guard let estimate, estimate > .zero else { return nil }
        return estimate
    }

    private static func finiteDate(_ date: Date?) -> TimeInterval? {
        guard let date else { return nil }
        let timestamp = date.timeIntervalSinceReferenceDate
        return timestamp.isFinite ? timestamp : nil
    }

    private static func nonEmptyProject(_ project: String?) -> String? {
        guard let project else { return nil }
        let trimmed = project.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
