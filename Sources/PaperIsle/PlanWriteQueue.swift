import Foundation
import Observation

/// One lane per workspace. Capture immutable inputs when a request reaches
/// the front, so two consecutive edits of different tasks can both succeed.
@MainActor @Observable
final class PlanWriteQueue {
    private(set) var busy = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    private let activityChanged: @MainActor () -> Void

    init(activityChanged: @escaping @MainActor () -> Void = {}) {
        self.activityChanged = activityChanged
    }

    func run(_ operation: @MainActor () async throws -> Void) async throws {
        try Task.checkCancellation()
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
            activityChanged()
        }
        defer {
            if waiting.isEmpty {
                busy = false
                activityChanged()
            } else {
                waiting.removeFirst().resume()
            }
        }
        // A cancelled waiter passes the lane on without preparing any bytes.
        try Task.checkCancellation()
        try await operation()
    }
}
