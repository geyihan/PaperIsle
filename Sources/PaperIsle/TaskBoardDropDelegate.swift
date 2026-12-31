import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

enum TaskBoardDropDirection: Equatable {
    case previousColumn
    case nextColumn
    case up
    case down
}

enum TaskBoardDropPolicy {
    static let edgeInset: CGFloat = 28
    static let scrollThrottle: TimeInterval = 0.35
    static let animationDuration: Double = 0.18
    static let verticalStep = 3
}

enum TaskBoardDropEdge {
    static func directions(location: CGPoint, extent: CGSize,
                           edge: CGFloat = TaskBoardDropPolicy.edgeInset) -> [TaskBoardDropDirection] {
        guard edge > .zero, location.x.isFinite, location.y.isFinite,
              extent.width.isFinite, extent.height.isFinite else { return [] }
        var result: [TaskBoardDropDirection] = []
        if extent.width > edge * 2 {
            if location.x <= edge { result.append(.previousColumn) }
            else if location.x >= extent.width - edge { result.append(.nextColumn) }
        }
        if extent.height > edge * 2 {
            if location.y <= edge { result.append(.up) }
            else if location.y >= extent.height - edge { result.append(.down) }
        }
        return result
    }
}

/// DropDelegate keeps the existing versioned move closure while exposing the
/// pointer location needed for edge scrolling. The delegate never writes a
/// task itself. It resolves the transfer payload and forwards one move request
/// after the drop completes.
struct TaskBoardDropDelegate: DropDelegate {
    static let types: [UTType] = [.paperIslePlanSchedule]
    static let single = 1

    let extent: CGSize
    let move: ([TaskBoardTransfer]) -> Bool
    let targeted: (Bool) -> Void
    let edgeAction: (TaskBoardDropDirection) -> Void

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        targeted(false)
    }

    func performDrop(info: DropInfo) -> Bool {
        targeted(false)
        let providers = info.itemProviders(for: Self.types)
        guard providers.count == Self.single, let provider = providers.first else {
            PlanArchivePolicy.log.error("Board drop rejected, providers=\(providers.count)")
            return false
        }
        _ = provider.loadTransferable(type: TaskBoardTransfer.self) { result in
            Task { @MainActor in
                guard let value = try? result.get() else {
                    PlanArchivePolicy.log.error("Board drop payload decode failed")
                    return
                }
                _ = move([value])
            }
        }
        return true
    }

    private func update(_ info: DropInfo) {
        targeted(true)
        for direction in TaskBoardDropEdge.directions(location: info.location, extent: extent) {
            edgeAction(direction)
        }
    }
}
