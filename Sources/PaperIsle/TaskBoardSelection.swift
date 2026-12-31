import Foundation

/// The pure selection state used by the task board. The order is supplied by
/// the visible projection so selection never depends on the view's layout.
struct TaskBoardSelection: Equatable, Sendable {
    enum Intent: String, Sendable {
        case replace
        case toggle
        case extend
    }

    enum ValidationError: Error, Equatable, Sendable {
        case emptyOrder
        case duplicateIdentifier(UUID)
        case unknownIdentifier(UUID)
    }

    private(set) var ids: Set<UUID>
    private(set) var anchor: UUID?

    init(ids: Set<UUID> = [], anchor: UUID? = nil) {
        self.ids = ids
        self.anchor = anchor.flatMap(ids.contains) == true ? anchor : nil
    }

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    func contains(_ id: UUID) -> Bool { ids.contains(id) }

    /// Applies a click or keyboard selection intent against the current
    /// visible ordering. The returned value is independent of SwiftUI state.
    func applying(_ id: UUID, ordered: [UUID], intent: Intent) throws -> Self {
        try Self.validate(ordered)
        guard ordered.contains(id) else { throw ValidationError.unknownIdentifier(id) }

        var next = self
        switch intent {
        case .replace:
            next.ids = [id]
            next.anchor = id
        case .toggle:
            if next.ids.remove(id) == nil { next.ids.insert(id) }
            next.anchor = id
        case .extend:
            let start = next.anchor ?? id
            guard let startIndex = ordered.firstIndex(of: start),
                  let endIndex = ordered.firstIndex(of: id) else {
                next.ids = [id]
                next.anchor = id
                return next
            }
            let lower = min(startIndex, endIndex)
            let upper = max(startIndex, endIndex)
            next.ids = Set(ordered[lower...upper])
            next.anchor = start
        }
        return next
    }

    /// Removes cards that are no longer visible after a reload, search or
    /// filter change. The anchor is cleared when it is no longer usable.
    func reconciled(ordered: [UUID]) throws -> Self {
        try Self.validate(ordered)
        let visible = Set(ordered)
        var next = self
        next.ids.formIntersection(visible)
        if let anchor, !visible.contains(anchor) { next.anchor = nil }
        return next
    }

    func clearing() -> Self { Self() }

    static func validate(_ ordered: [UUID]) throws {
        guard !ordered.isEmpty else { throw ValidationError.emptyOrder }
        var seen = Set<UUID>(minimumCapacity: ordered.count)
        for id in ordered where !seen.insert(id).inserted {
            throw ValidationError.duplicateIdentifier(id)
        }
    }
}
