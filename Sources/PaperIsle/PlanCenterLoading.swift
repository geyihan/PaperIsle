import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    func load(_ input: PlanRequest) async {
        guard store.issue == nil else { return }
        let prefs = store.preferences, items = store.items, deps = store.dependencies
        let catalog = input.omniEnabled ? store.catalog : nil
        var libraries = [UUID: String]()
        for shelf in model.shelves { libraries[shelf.id] = shelf.displayName }
        let work = Task.detached(priority: .userInitiated) { [libraries] in
            let calendar = input.calendarEnabled && input.filter.scope != .unscheduled
                ? CalendarBusyFeed.query(input.filter.interval) : .init(status: .off)
            return try PlanCalendarSnapshot(request: input, items: items, preferences: prefs, libraries: libraries,
                                            catalog: catalog, dependencies: deps, calendar: calendar)
        }
        do {
            let loaded = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == input else { return }
            let output = loaded.projection
            calendarPage = loaded
            rendered = input
            PlanArchivePolicy.log.debug("Calendar ready, group=\(prefs.group.rawValue, privacy: .public), shortcuts=\(output.buckets.count), selected=\(output.selected.count)")
            if output.selected != filter.selected { filter.selected = output.selected }
            if !openedSeed, let seed {
                openedSeed = true
                if model.planner.inspectionID == seed.id {
                    guard let existing = items.first(where: { $0.id == seed.id }), existing == seed, !existing.missing, existing.origin != .omniFocus || input.omniEnabled,
                          try prefs.workScope.resolve(catalog: catalog).includes(existing)
                    else { problem = MaterialPolicy.pending; return }
                    edit(existing)
                } else if seed.origin == .omniFocus {
                    guard model.omniEnabled, let id = seed.remoteID, seed.key != nil,
                          let task = items.first(where: { $0.id == seed.id && $0.remoteID == id && $0.key == seed.key })
                    else { problem = TaskLinkArchivePolicy.stale.message; return }
                    edit(task)
                } else if let existing = PlanWorkflow.existing(seed, items: items) { edit(existing) }
                else if seed.origin == .local {
                    create(.init(version: store.generation, day: seed.planned, filter: filter, seed: seed))
                } else { dialog = .editor(seed, nil) }
            }
        } catch is CancellationError {} catch {
            guard request == input else { return }
            problem = error.localizedDescription
            calendarPage = nil
        }
    }

    func refreshManually() {
        guard sync.canStartManual, store.issue == nil, model.omniEnabled else { return }
        clearFeedback()
        sync.startManual { summary in
            feedback = summary.message
        }
    }
}
