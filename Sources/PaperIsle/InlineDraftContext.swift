import Foundation

/// The single inline-creation session owned by PlanCenter. The editor object
/// remains separate because it is an observable reference used by SwiftUI.
@MainActor
struct InlineDraftContext: Equatable {
    enum Phase: String, Equatable, Sendable {
        case idle
        case preparing
        case editing
        case saving
    }

    enum Surface: String, Equatable, Sendable {
        case calendar
        case projects
        case today
        case quadrants
        case taskBoard
    }

    enum Operation: Equatable, Sendable {
        case browse
        case create
        case mutate
    }

    static let idle = Self(requestID: nil, phase: .idle, surface: nil, anchor: nil)

    let requestID: UUID?
    let phase: Phase
    let surface: Surface?
    let anchor: UUID?

    init(requestID: UUID?, phase: Phase, surface: Surface?, anchor: UUID?) {
        self.requestID = requestID
        self.phase = phase
        self.surface = surface
        self.anchor = anchor
    }

    var isActive: Bool { phase != .idle }
    var isPreparing: Bool { phase == .preparing }
    var isEditing: Bool { phase == .editing }
    var isSaving: Bool { phase == .saving }
    var allowsBrowsing: Bool { true }

    func permits(_ operation: Operation) -> Bool {
        switch operation {
        case .browse: allowsBrowsing
        case .create, .mutate: !isActive
        }
    }
}
