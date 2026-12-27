import Foundation
import Observation

/// Only the latest request may publish or consume Return. OCR can refresh
/// the current request without turning a history restore into a new search.
@MainActor @Observable
final class WorkspaceSearchSession {
    struct Intent: Equatable {
        let preferred: EntryKey?
        let afterInlineEdit: Bool
        let restoring: BrowsePage?
    }

    private struct Request {
        let id = UUID()
        let intent: Intent
        var submit: Bool
    }

    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var busy = false
    private(set) var generation = UUID()
    var pendingIntent: Intent? { request?.intent }

    deinit { task?.cancel() }

    func begin(_ intent: Intent, preservingSubmit: Bool = false,
               work: @escaping @MainActor (UUID) async -> Void) {
        let next = Request(intent: intent, submit: preservingSubmit && request?.submit == true)
        task?.cancel()
        request = next
        generation = next.id
        if !busy { busy = true }
        task = Task { [weak self, id = next.id] in
            guard !Task.isCancelled, self?.isCurrent(id) == true else { return }
            await work(id)
            self?.finish(id)
        }
    }

    func requestSubmit() -> Bool {
        guard request != nil else { return false }
        request?.submit = true
        return true
    }

    func cancelAutoOpen() { request?.submit = false }
    func isCurrent(_ id: UUID) -> Bool { request?.id == id }

    @discardableResult
    func finish(_ id: UUID) -> Bool {
        guard let active = request, active.id == id else { return false }
        request = nil
        task = nil
        busy = false
        return active.submit
    }

    func cancel() {
        guard let id = request?.id else { return }
        task?.cancel()
        finish(id)
    }
}
