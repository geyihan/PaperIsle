import Foundation
import Combine
import EventKit
import IsleCore
import OSLog

/// A catalog clock only covers an event while the timeline can still use it.
/// Neither switching extensions nor changing time zones edits the plan archive.
struct CalendarMirrorCoverage {
    private struct Key: Equatable {
        let generation: UUID
        let omniEnabled: Bool
        let zone: TimeZone
    }

    private var key: Key?
    private var occurrences = Set<UUID>()

    mutating func scheduled(_ items: [PlanItem], catalog: OmniCatalog?, generation: UUID,
                            omniEnabled: Bool) -> Set<UUID> {
        let current = Key(generation: generation, omniEnabled: omniEnabled, zone: .current)
        if key != current {
            occurrences = CalendarMirrorIndex.scheduled(items, catalog: omniEnabled ? catalog : nil)
            key = current
            let count = occurrences.count
            CalendarSyncPolicy.log.debug("Calendar mirror coverage updated, scheduled=\(count, privacy: .public), omni=\(omniEnabled, privacy: .public)")
        }
        return occurrences
    }
}

@MainActor
final class CalendarSyncController: ObservableObject {
    private typealias Feed = CalendarBusyFeed
    private typealias Policy = CalendarSyncPolicy
    private typealias Snapshot = CalendarSyncStore.Snapshot
    private typealias Decision = CalendarSyncDecision

    @Published private(set) var config = CalendarSyncConfig()
    @Published private(set) var revision = UUID()
    /// Only a durable receipt change or the loss of an existing snapshot
    /// invalidates a local undo. A read-only preview never advances this token.
    @Published private(set) var receiptRevision = UUID()
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var problem: String?
    @Published private(set) var rows = [CalendarSyncRow]()
    @Published private(set) var linkedOccurrences = Set<UUID>()
    @Published private var verified: CalendarSyncReport?

    // Reading the badge must never request permission, open EventKit or
    // schedule a synchronization, even when the preview is out of date.
    var report: CalendarSyncReport? {
        guard let previewVersion, previewVersion == model?.plans.generation else { return nil }
        return verified
    }

    var status: CalendarSyncStatus {
        CalendarSyncStatus(report: report, busy: busy, failed: problem != nil)
    }

    private weak var model: Workspace?
    private let store: CalendarSyncStore
    private let events: any CalendarEventTransport
    private let settings: @Sendable () -> CalendarBusyFeed.Settings
    private let readable: @Sendable () -> Bool
    private let sources: @MainActor () -> [CalendarBusyFeed.Source]
    private let readBusy: CalendarReceiveReview.Query
    private let live: Bool
    private var snapshot: Snapshot?
    private var opening: Feed.Settings?
    private var observation: EKEventStore?
    private var subscriptions = Set<AnyCancellable>()
    private var previewChanges = Set<AnyCancellable>()
    private var planChanges: AnyCancellable?
    private var timer: Task<Void, Never>?
    private var job: Task<Void, Never>?
    private var access: CalendarSyncAccess?
    private var pauseRequested = false
    private var previewVersion: UUID?
    private var coverage = CalendarMirrorCoverage()
    private var decisions = [UUID: Decision]()

    init(model: Workspace, events: any CalendarEventTransport = CalendarEventKit(),
         settings: @escaping @Sendable () -> CalendarBusyFeed.Settings = { CalendarBusyFeed.settings() },
         readable: @escaping @Sendable () -> Bool = { CalendarBusyFeed.readable },
         sources: @escaping @MainActor () -> [CalendarBusyFeed.Source] = { CalendarBusyFeed.sources() },
         live: Bool = true, readBusy: CalendarReceiveReview.Query? = nil) {
        self.model = model
        self.store = CalendarSyncStore(home: model.files.home)
        self.events = events
        self.settings = settings
        self.readable = readable
        self.sources = sources
        self.live = live
        // An isolated transport must never query the user's real calendars.
        self.readBusy = readBusy ?? { range in
            live ? CalendarBusyFeed.query(range) : CalendarBusyFeed.Result(status: .ready)
        }
    }

    func start() {
        if live, subscriptions.isEmpty, let model {
            Feed.changes.sink { [weak self] notification in
                guard let self, notification.object as? CalendarSyncController !== self else { return }
                switch notification.name {
                case .EKEventStoreChanged, .NSCalendarDayChanged, .NSSystemTimeZoneDidChange:
                    self.expireReport()
                default: break
                }
                self.refresh()
            }.store(in: &subscriptions)
            model.$local.map(\.extensions).removeDuplicates().dropFirst().sink { [weak self] _ in
                self?.invalidate()
                self?.schedule()
                // @Published emits before assigning local. Read the committed
                // extension state on the next main-actor turn, even in manual mode.
                Task { @MainActor [weak self] in self?.updateMirrors() }
            }.store(in: &subscriptions)
        }
        refresh()
    }

    private func refresh() {
        let now = settings()
        let allowed = now.enabled && readable()
        if live {
            if !allowed { observation = nil }
            else if observation == nil { observation = EKEventStore() }
        }
        if opening != now || !allowed { invalidate() }
        opening = now
        if !busy { reload() }
        if allowed { schedule() }
    }

    private func reload() {
        do {
            let saved = try store.read()
            if saved != snapshot { accept(saved) }
            else { reconcile(saved) }
        } catch {
            if snapshot != nil { receiptRevision = UUID() }
            snapshot = nil
            config.enabled = false
            invalidate()
            fail(error)
        }
    }

    private func accept(_ saved: Snapshot) {
        expireReport()
        if snapshot != saved { receiptRevision = UUID() }
        snapshot = saved
        linkedOccurrences = Set(saved.value.links.keys)
        reconcile(saved)
    }

    private func reconcile(_ saved: Snapshot) {
        var value = saved.value.config
        if opening?.enabled != true || saved.value.grant != opening?.grant { value.enabled = false }
        if config != value {
            config = value
            invalidate()
        }
        guard live else { return }
        if opening?.enabled == true && (!saved.value.links.isEmpty || (value.enabled && value.automatic)) {
            if planChanges == nil {
                planChanges = model?.plans.$generation.dropFirst().sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.updateMirrors()
                        self?.schedule()
                    }
                }
            }
            updateMirrors(notify: false)
        } else {
            planChanges = nil
            coverage = CalendarMirrorCoverage()
            CalendarMirrorIndex.publish([:], scheduled: [])
        }
    }

    private func scheduledOccurrences(_ model: Workspace) -> Set<UUID> {
        guard live else { return [] }
        return coverage.scheduled(model.plans.items, catalog: model.plans.catalog,
                                  generation: model.plans.generation, omniEnabled: model.omniEnabled)
    }

    private func updateMirrors(notify: Bool = true) {
        guard live, planChanges != nil, let model, let snapshot, opening?.enabled == true else { return }
        if CalendarMirrorIndex.publish(snapshot.value.links, scheduled: scheduledOccurrences(model)), notify {
            NotificationCenter.default.post(name: Feed.refresh, object: self)
        }
    }

    private func observeReport(in model: Workspace) {
        // Opening the app with calendar sync off must not load the plan archive.
        // Manual previews with no links still need to expire on subsequent edits.
        guard previewChanges.isEmpty else { return }
        model.plans.$generation.dropFirst().sink { [weak self] _ in
            self?.expireReport()
        }.store(in: &previewChanges)
        if config.origins.contains(.omniFocus), model.omniEnabled {
            model.omniRefresh.$requiresRefresh.removeDuplicates().dropFirst().sink { [weak self] _ in
                self?.expireReport()
            }.store(in: &previewChanges)
        }
    }

    private func expireReport() {
        previewChanges.removeAll()
        if verified != nil { verified = nil }
    }

    private func invalidate() {
        access?.cancel()
        timer?.cancel()
        expireReport()
        previewVersion = nil
        revision = UUID()
        decisions.removeAll()
        rows.removeAll()
        message = nil
        problem = nil
    }

    private func schedule() {
        timer?.cancel()
        guard live, config.enabled, config.automatic, readable(), opening?.enabled == true else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: Policy.delay) } catch { return }
            self?.runAutomatic()
        }
    }

    func runAutomatic() {
        guard let model, config.enabled, config.automatic, !pauseRequested else { return }
        guard !busy, !model.editingPlan, !model.inProgress, !model.omniWrites.busy,
              !model.omniEnabled || model.omniRefresh.reading == nil else { schedule(); return }
        begin(.automatic)
    }

    private func authorized(_ model: Workspace) throws -> CalendarSyncAccess {
        guard let opening, opening == settings(), opening.enabled, !model.inProgress,
              !live || model.calendarWorkspaceReady, readable() else { throw Policy.unavailable }
        let result = CalendarSyncAccess(settings: settings, readable: readable, expected: opening,
            home: store.home, omni: model.omniEnabled ? model.extensions : nil)
        try result.verify()
        return result
    }

    private func input(_ model: Workspace, for rules: CalendarSyncConfig) throws -> CalendarSyncInput {
        guard model.plans.issue == nil, !model.omniWrites.busy,
              !model.omniEnabled || model.omniRefresh.reading == nil else { throw Policy.changed }
        var rules = rules
        if model.omniEnabled, rules.origins.contains(.omniFocus),
           try model.omniRefresh.requiresRefresh || OmniWriteCheckpoint(home: store.home).pending() != nil {
            rules.origins.remove(.omniFocus)
            guard !rules.origins.isEmpty else { throw OmniWritePolicy.pending }
            problem = OmniWritePolicy.pending.message
        }
        return CalendarSyncInput(items: model.plans.items, preferences: model.plans.preferences,
            catalog: model.omniEnabled ? model.plans.catalog : nil, omniEnabled: model.omniEnabled, config: rules,
            dependencies: model.plans.dependencies)
    }

    func projection(for rules: CalendarSyncConfig) throws -> CalendarTaskProjection {
        guard let model else { throw Policy.unavailable }
        _ = try authorized(model)
        try model.plans.checkRevision(model.plans.generation)
        let reviewed = try input(model, for: rules)
        // Background sync may continue for local tasks while OmniFocus is
        // pending. A settings review must cover every source being authorized.
        guard reviewed.config.origins == rules.origins else { throw OmniWritePolicy.pending }
        return try reviewed.projection()
    }

    func writeReviewSnapshot() throws -> CalendarSyncStore.Snapshot {
        guard !busy, let snapshot else { throw Policy.changed }
        try store.check(snapshot)
        return snapshot
    }

    /// A second instance can replace the receipt file without sending a
    /// process-local notification. Refresh the mirror index before retrying.
    func checkBatchReceipts(_ expected: CalendarSyncStore.Snapshot?) throws {
        guard !busy else { throw Policy.changed }
        guard let expected, expected == snapshot else {
            reload()
            throw Policy.changed
        }
    }

    func configure(_ rules: CalendarSyncConfig, replacing expected: UUID) throws {
        guard !busy, let model, expected == revision, let snapshot else { throw Policy.changed }
        let permit = try authorized(model)
        try rules.validate()
        if rules.enabled {
            guard model.omniEnabled || !rules.origins.contains(.omniFocus) else { throw Policy.unavailable }
            let directory = try CalendarWriteDirectory(sources())
            let projects = try projection(for: rules).projects
            let reviewed = try directory.prepare(rules, saved: config, projects: projects)
            guard reviewed.config == rules else { throw Policy.changed }
        }
        var archive = snapshot.value
        archive.config = rules
        archive.grant = permit.expected.grant
        let saved = try store.withExclusiveSync {
            try permit.verify()
            return try store.save(archive, replacing: snapshot)
        }
        accept(saved)
        if revision == expected { invalidate() }
        message = Policy.prepared
        Policy.log.info("Calendar sync rules confirmed")
        schedule()
    }

    func pause() {
        invalidate()
        if busy { pauseRequested = true; return }
        pauseRequested = false
        do {
            guard let snapshot else { throw Policy.changed }
            var value = snapshot.value
            value.config.enabled = false
            accept(try store.withExclusiveSync { try store.save(value, replacing: snapshot) })
            message = Policy.paused
            Policy.log.info("Calendar sync paused")
        } catch { reload(); fail(error) }
    }

    func createCalendar(name: String, accountID: String) async throws -> String {
        guard !busy, let model, let snapshot else { throw Policy.changed }
        let permit = try authorized(model)
        let checked = try CalendarWriteDirectory(sources()).checkedName(name, accountID: accountID)
        busy = true
        access = permit
        defer { finish() }
        let id = try await Task.detached(priority: .userInitiated) { [events, store] in
            try store.withExclusiveSync {
                try events.createCalendar(name: checked, accountID: accountID) {
                    try permit.verify()
                    try store.check(snapshot)
                }
            }
        }.value
        try permit.verify()
        guard Feed.Settings.valid(id) else { throw Policy.destination }
        return id
    }

    func preview() { begin(.preview) }
    func synchronize() { begin(.all) }
    func synchronize(ids: Set<UUID>) { begin(.selected(ids)) }
    func resolve(_ row: CalendarSyncRow, action: CalendarSyncAction) { begin(.resolve(row, action)) }
    func waitForIdle() async { await job?.value }

    private enum Mode {
        case preview, all, automatic, selected(Set<UUID>), resolve(CalendarSyncRow, CalendarSyncAction)

        var action: CalendarSyncAction? {
            if case .resolve(_, let action) = self { return action }
            return nil
        }
        var ids: Set<UUID>? {
            switch self {
            case .selected(let ids): ids
            case .resolve(let row, _): [row.id]
            default: nil
            }
        }
    }

    private func begin(_ mode: Mode) {
        guard !busy else { return }
        busy = true
        message = nil
        problem = nil
        let requested = revision
        job = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            guard requested == revision, !pauseRequested else { return }
            do { try await synchronize(mode) }
            catch {
                expireReport()
                decisions.removeAll()
                rows.removeAll()
                reload()
                fail(error)
            }
        }
    }

    private func finish() {
        access = nil
        busy = false
        job = nil
        if opening != settings() || !readable() { refresh() }
        if pauseRequested { pause() }
    }

    private func fail(_ error: Error) {
        problem = (error as? Problem)?.message ?? Policy.failed
        Policy.log.warning("Calendar operation stopped, confirmation required")
    }
}

private extension CalendarSyncController {
    func worker(_ model: Workspace, _ permit: CalendarSyncAccess) -> CalendarSyncWorker {
        return CalendarSyncWorker(store: store, events: events, access: permit,
                           checkPlan: model.plans.reviewRevisionCheck(), live: live, scheduled: scheduledOccurrences(model),
                           readBusy: readBusy)
    }

    private func scan(_ model: Workspace, permit: CalendarSyncAccess, version: UUID, saved: Snapshot) async throws -> [Decision] {
        let input = try input(model, for: config)
        let read = worker(model, permit)
        let result = try await Task.detached(priority: .utility) { try read.scan(input, snapshot: saved) }.value
        try permit.check()
        guard model.plans.generation == version, model.omniEnabled == input.omniEnabled else { throw Policy.changed }
        if input.omniEnabled, input.config.origins.contains(.omniFocus), model.omniRefresh.requiresRefresh {
            throw OmniWritePolicy.pending
        }
        return result
    }

    private func selected(_ mode: Mode, in latest: [Decision], version: UUID,
                          calendars: [String: String]) throws -> [Decision] {
        let today = PlanPolicy.calendar.startOfDay(for: .now)
        if let ids = mode.ids {
            guard !ids.isEmpty, ids.count <= Policy.batchLimit, previewVersion == version,
                  let report else { throw Policy.changed }
            let matches = latest.filter { ids.contains($0.row.id) }
            guard matches.count == ids.count else { throw Policy.changed }
            for entry in matches {
                guard let old = decisions[entry.row.id], entry.samePreview(as: old) else { throw Policy.changed }
                // An EventKit identifier can survive a rename or a permission change.
                // Compare both ends of a move before dispatching any part of the batch.
                for id in [entry.row.calendarID, entry.row.remoteCalendarID].compactMap({ $0 }) {
                    guard calendars[id] == report.calendars[id] else { throw Policy.changed }
                }
                if case let .resolve(row, action) = mode {
                    guard row == entry.row, entry.allows(action), row.reviewActions(in: calendars).contains(action)
                    else { throw Policy.changed }
                } else {
                    guard entry.row.canBatch(in: calendars) else { throw Policy.changed }
                }
            }
            return matches
        }
        return latest.filter { entry in
            // Confirmation of an interrupted write or a disappearance only
            // records verified facts on this Mac, even during manual preview.
            if entry.needsReceipt { return true }
            if case .preview = mode { return false }
            guard entry.row.canBatch(in: calendars) else { return false }
            if case .automatic = mode, entry.row.state == .create {
                return (entry.row.local?.start ?? .distantPast) >= today
            }
            return true
        }
    }

    private func receive(_ entry: Decision, worker: CalendarSyncWorker, saved: Snapshot,
                 model: Workspace, version: UUID) async throws -> Snapshot {
        let event = try await Task.detached(priority: .utility) {
            try worker.confirmReceive(entry, saved)
        }.value
        guard var link = entry.link, let draft = entry.draft, draft.calendarID == event.calendarID,
              !model.inProgress, !model.omniWrites.busy, !model.omniEnabled || model.omniRefresh.reading == nil
        else { throw Policy.changed }
        try link.adopt(event)
        if draft.localTitleHash != event.titleHash { link.acceptedLocalTitle = draft.localTitleHash }
        var archive = saved.value
        archive.links[entry.row.id] = link
        return try store.withExclusiveSync {
            try worker.verify(saved)
            try worker.verifyOrigin(entry)
            if entry.item.origin == .omniFocus && model.omniRefresh.requiresRefresh { throw OmniWritePolicy.pending }
            try model.plans.applyCalendarMove(entry.item, interval: event.interval, version: version) {
                try worker.access.check()
            }
            return try store.save(archive, replacing: saved)
        }
    }

    private func synchronize(_ mode: Mode) async throws {
        guard let model, var current = snapshot, config.enabled, current.value.config == config,
              current.value.grant == opening?.grant else { throw Policy.unavailable }
        let permit = try authorized(model)
        access = permit
        // Resolve writable destinations once per transaction. Use exactly
        // this directory for both the status counts and the selection sheet.
        let calendars = try CalendarWriteDirectory(sources()).labels
        let starting = current
        defer {
            if live, starting != snapshot {
                NotificationCenter.default.post(name: Feed.refresh, object: self)
            }
        }
        var version = model.plans.generation
        let initial = try await scan(model, permit: permit, version: version, saved: current)
        let targets = try selected(mode, in: initial, version: version, calendars: calendars)
        let action = mode.action
        var count = Int.zero
        var failed = false
        // A failed destination must not starve later tasks. Manual requests
        // already enforce the batch limit. Yield between automatic groups.
        for (index, entry) in targets.enumerated() {
            if index.isMultiple(of: Policy.batchLimit) { await Task.yield() }
            if entry.item.origin == .omniFocus && model.omniRefresh.requiresRefresh {
                failed = true
                problem = OmniWritePolicy.pending.message
                continue
            }
            try permit.check()
            guard version == model.plans.generation, !model.inProgress, !model.omniWrites.busy,
                  !model.omniEnabled || model.omniRefresh.reading == nil else { throw Policy.changed }
            if case .automatic = mode, model.editingPlan { schedule(); break }
            let writer = worker(model, permit)
            let baseline = current
            do {
                if entry.row.state == .receive || action == .useCalendar {
                    current = try await receive(entry, worker: writer, saved: baseline, model: model, version: version)
                    version = model.plans.generation
                } else {
                    current = try await Task.detached(priority: .utility) {
                        try writer.commit(entry, action: action, replacing: baseline)
                    }.value
                }
                accept(current)
                count += 1
            } catch {
                // A missing receipt is a durable pending entry. Never replace
                // someone else's new snapshot or keep sending stale commands.
                try permit.check()
                let incomplete = error as? CalendarSyncWorker.Incomplete
                let owned = incomplete?.saved ?? baseline
                guard owned.value.config == config, owned.value.grant == permit.expected.grant else { throw Policy.changed }
                try store.check(owned)
                current = owned
                accept(current)
                let cause = incomplete?.cause ?? error
                fail(cause)
                if case CalendarSyncError.ambiguous = cause { problem = Policy.review }
                failed = true
            }
        }
        let final: [Decision]
        if current != starting || failed {
            final = try await scan(model, permit: permit, version: version, saved: current)
        } else { final = initial }
        try permit.check()
        decisions = Dictionary(uniqueKeysWithValues: final.map { ($0.row.id, $0) })
        rows = final.map(\.row)
        previewVersion = version
        let result = CalendarSyncReport(rows: rows, calendars: calendars)
        observeReport(in: model)
        verified = result
        if case .preview = mode {} else { message = Policy.summary(count, result.review) }
        if case .automatic = mode, !failed, targets.contains(where: { $0.link?.status == .pending }) { schedule() }
        Policy.log.info("Calendar sync finished, verified=\(count, privacy: .public), changes=\(result.changes, privacy: .public), review=\(result.review, privacy: .public)")
    }
}

private extension CalendarSyncDecision {
    var needsReceipt: Bool {
        switch row.state {
        case .current: event != link?.record
        case .detached: link?.status == .linked
        default: false
        }
    }
}
