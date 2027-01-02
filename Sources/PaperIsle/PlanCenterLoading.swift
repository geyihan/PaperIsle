import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    /// Refresh derived progress at a start/end boundary without reading EventKit
    /// again. A schedule, permission or timezone change cancels this task.
    func observeCalendar(_ input: PlanRequest) async {
        var feed: CalendarBusyFeed.Result?
        while !Task.isCancelled, request == input, store.issue == nil {
            await load(input, feed: feed)
            guard !Task.isCancelled, request == input, rendered == input,
                  let page = calendarPage, let change = page.nextExecutionChange else { return }
            feed = page.calendar
            let delay = change.timeIntervalSinceNow
            guard delay.isFinite else { return }
            if delay > .zero {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
        }
    }

    private func load(_ input: PlanRequest, feed: CalendarBusyFeed.Result?) async {
        if input == request,
           let transition = inlineCreationTransition,
           !transition.allows(from: rendered, to: input, createdID: createdID) {
            inlineCreationTransition = nil
        }
        guard store.issue == nil, input.version == store.generation else {
            if store.issue != nil || input == request { inlineCreationTransition = nil }
            return
        }
        let prefs = store.preferences, items = store.items, deps = store.dependencies
        let catalog = input.omniEnabled ? store.catalog : nil
        let derivedCache = store.derivedCache
        var libraries = [UUID: String]()
        for shelf in model.shelves { libraries[shelf.id] = shelf.displayName }
        let work = Task.detached(priority: .userInitiated) { [libraries] in
            let calendar = feed ?? (input.calendarEnabled && input.filter.scope != .unscheduled
                ? CalendarBusyFeed.query(input.filter.interval) : .init(status: .off))
            let now = Date.now
            let derived = try await derivedCache.snapshot(
                items: items, catalog: catalog, preferences: prefs, dependencies: deps,
                generation: input.version, enabled: input.omniEnabled, now: now, zone: input.zone, surface: .calendar
            )
            return try PlanCalendarSnapshot(request: input, items: items, preferences: prefs, libraries: libraries,
                                            catalog: catalog, dependencies: deps, calendar: calendar, now: now,
                                            derivedSnapshot: derived)
        }
        do {
            let loaded = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == input else { return }
            let output = loaded.projection
            calendarPage = loaded
            rendered = input
            inlineCreationTransition = nil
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
            inlineCreationTransition = nil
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
