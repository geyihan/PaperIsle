import Foundation

/// Display-only ordering for the board. Manual order remains the persisted
/// archive order and is the only mode that permits drag reordering.
enum TaskBoardSortPreset: String, CaseIterable, Identifiable, Sendable {
    case manual = "手动"
    case title = "标题"
    case estimate = "估时"
    case planned = "排期"

    var id: Self { self }

    static func resolve(_ raw: String) -> Self {
        Self(rawValue: raw) ?? .manual
    }
}
