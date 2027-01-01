import Foundation

package struct PlanDependency: Identifiable, Codable, Equatable, Hashable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case finishToStart
    }

    package let id: UUID
    package let predecessorID: UUID
    package let successorID: UUID
    package var kind: Kind
    package var lagDays: Int

    package init(id: UUID = UUID(), predecessorID: UUID, successorID: UUID,
                 kind: Kind = .finishToStart, lagDays: Int = .zero) {
        self.id = id
        self.predecessorID = predecessorID
        self.successorID = successorID
        self.kind = kind
        self.lagDays = lagDays
    }
}
