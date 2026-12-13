import Combine
import Foundation
import IsleCore
import OSLog

/// A session-only comparison of committed imports. Neither a failed request nor
/// an edit to a local plan can replace the last successful comparison.
@MainActor
final class OmniSyncActivity: ObservableObject {
    enum Source: String, Sendable {
        case manual = "手动读取"
        case automatic = "自动读取"
        case verification = "写后核对"
    }

    struct Batch: Identifiable, Sendable {
        let id: UUID
        let source: Source
        let changes: OmniSyncChanges
    }

    struct State {
        var latest: Batch?
        var lastChanges: Batch?
        var comparing = false
        var comparisonFailed = false
    }

    @Published private(set) var state = State()
    private var pending: Task<Void, Never>?
    private var session = UUID()
    private var newest: UUID?

    func clear() {
        session = UUID()
        newest = nil
        pending?.cancel()
        pending = nil
        state = State()
    }

    func waitForComparison() async {
        await pending?.value
    }

    func record(before: [PlanItem], beforeCatalog: OmniCatalog?, after: [PlanItem],
                afterCatalog: OmniCatalog?, firstRead: Bool, at: Date, source: Source) {
        let prior = pending, epoch = session, id = UUID()
        newest = id
        state.comparing = true
        // Preserve commit order even when two reads share the same timestamp.
        // Run the potentially large comparison outside the UI actor.
        pending = Task { [weak self] in
            await prior?.value
            guard !Task.isCancelled, self?.session == epoch else { return }
            let work = Task.detached(priority: .utility) {
                try OmniSyncChanges.make(before: before, beforeCatalog: beforeCatalog, after: after,
                                         afterCatalog: afterCatalog, firstRead: firstRead, at: at)
            }
            let output = await withTaskCancellationHandler(operation: { await work.result }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled, session == epoch else { return }
            var value = state
            switch output {
            case .success(let changes):
                let batch = Batch(id: id, source: source, changes: changes)
                value.latest = batch
                if firstRead { value.lastChanges = nil }
                else if !changes.rows.isEmpty { value.lastChanges = batch }
                value.comparisonFailed = false
                PlanArchivePolicy.log.info("Compared committed OmniFocus tasks, changes \(changes.rows.count, privacy: .public)")
            case .failure:
                value.latest = nil
                value.comparisonFailed = true
                PlanArchivePolicy.log.error("OmniFocus comparison unavailable, committed plans unchanged")
            }
            if newest == id {
                value.comparing = false
                pending = nil
            }
            state = value
        }
    }
}
