import Combine
import Foundation
import OSLog
import IsleCore

/// One timer and one reader for both planner and application scopes. A cancelled
/// script keeps its slot until it exits, even if the next interval is already due.
@MainActor
final class OmniRefreshController: ObservableObject {
    typealias Trigger = OmniPlanSync.Trigger
    typealias Summary = OmniPlanSync.Result
    typealias Read = @MainActor (Trigger) async throws -> Summary

    private let now: () -> Date
    private let read: Read
    let polling = OmniPollingWindow()
    private let settingsHome: URL?
    private(set) var permit: OmniAutomation.Permit
    private let checkpoint: OmniWriteCheckpoint?
    private var writeLease: OmniWriteCheckpoint.Lease?
    private var reservation: Data?
    private var writePermit: OmniAutomation.Permit?
    private var observation: OmniSyncRecovery?
    @Published private(set) var lastRecovery: OmniSyncRecovery?
    private var options = ExtensionPreferences() { didSet { updateManualAvailability() } }
    private var foreground = false
    private var blocked = false { didSet { updateManualAvailability() } }
    private var stopped = false { didSet { updateManualAvailability() } }
    private(set) var companionRefreshing = false
    private var writing = false { didSet { updateManualAvailability() } }
    private var lastAttempt: Date?
    private var timer: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    @Published private(set) var reading: Trigger? { didSet { updateManualAvailability() } }
    @Published private(set) var canStartManual = false
    @Published private(set) var nextAttempt: Date?
    @Published private(set) var failure: String?
    /// Unlike a window's transient banner, this survives dismissing the planner.
    @Published private(set) var lastFailure: String?
    @Published private(set) var paused = false
    @Published private(set) var requiresRefresh = false

    init(now: @escaping () -> Date = { Date() }, checkpoint: OmniWriteCheckpoint? = nil,
         settingsHome: URL? = nil, read: @escaping Read) {
        self.now = now
        self.checkpoint = checkpoint
        self.settingsHome = settingsHome
        self.permit = .init(settingsHome: settingsHome)
        self.read = read
    }

    deinit {
        timer?.cancel()
        operation?.cancel()
    }

    private var automatic: Bool {
        !companionRefreshing && !stopped && !blocked && !paused && !writing && (options.background || foreground) &&
            Trigger.automatic.permitted(options)
    }

    func configure(_ prefs: ExtensionPreferences, foreground: Bool, blocked: Bool) {
        guard !stopped else { return }
        let changed = !options.sameOmniSettings(as: prefs)
        options = prefs
        self.foreground = foreground
        self.blocked = blocked
        if changed {
            permit.invalidate()
            permit = OmniAutomation.Permit(settingsHome: settingsHome, settings: prefs)
            operation?.cancel()
            lastAttempt = nil
            if !Trigger.manual.permitted(prefs) { lastFailure = nil }
            paused = requiresRefresh && Trigger.manual.permitted(prefs)
            failure = paused ? OmniWritePolicy.verify : nil
            if !writing, !requiresRefresh, Trigger.manual.permitted(prefs), let checkpoint {
                do {
                    if try checkpoint.pending() != nil { requireVerification() }
                } catch { requireVerification(error.localizedDescription) }
            }
            Desktop.log.info("OmniFocus refresh policy updated, background \(prefs.background, privacy: .public)")
        } else if reading == .automatic && !automatic {
            operation?.cancel()
        }
        check()
    }

    /// Re-evaluate after a wake, a clock change, or the end of an edit.
    /// A missed period calls for a single current snapshot, never a backlog.
    func check() {
        guard automatic, reading == nil, let interval = options.refresh.interval else {
            clearTimer()
            return
        }
        let current = now()
        if options.refresh.isDue(lastAttempt: lastAttempt, now: current) {
            begin(.automatic)
            return
        }
        guard let due = lastAttempt?.addingTimeInterval(interval) else { return }
        if due == nextAttempt && timer != nil { return }
        clearTimer()
        nextAttempt = due
        // Measure from the scheduling decision, including time waiting for
        // the main actor. check() still verifies the wall clock and grants.
        let deadline = ContinuousClock.now.advanced(by: .seconds(due.timeIntervalSince(current)))
        timer = Task { @MainActor [weak self] in
            if ContinuousClock.now < deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.check()
        }
    }

    private func updateManualAvailability() {
        // A pause (including an uncertain write) disables automatic reads only.
        let available = !stopped && !blocked && !writing && reading == nil && Trigger.manual.permitted(options)
        if canStartManual != available { canStartManual = available }
    }

    func startManual(onSuccess: @escaping (Summary) -> Void = { _ in }) {
        guard canStartManual else { return }
        begin(.manual, onSuccess: onSuccess)
    }

    /// Release the preview without allowing a due automatic probe to take
    /// the manual read slot. A failed handoff never replays the request.
    func refreshCompanion(release: () -> Void, success: @escaping () -> Void, failure: @escaping () -> Void) {
        guard !companionRefreshing, !requiresRefresh, !writing, reading == nil, !stopped,
              Trigger.manual.permitted(options) else { failure(); return }
        companionRefreshing = true
        release()
        guard canStartManual else { companionRefreshing = false; failure(); check(); return }
        begin(.manual, onSuccess: { _ in success() }, onFailure: failure)
    }

    enum WriteSource { case completion, editor }

    // An editor sheet itself blocks refresh. Both entry points must reserve
    // the same slot and respect any still unverified remote mutation.
    func beginWrite(_ source: WriteSource, operation: OmniSyncRecovery.Operation? = nil,
                    items: [PlanItem] = [], store: PlanStore? = nil) throws {
        guard !stopped, !writing, reading == nil, source == .editor || !blocked else {
            throw OmniWritePolicy.busy
        }
        guard !requiresRefresh else {
            OmniWritePolicy.log.warning("Write blocked pending manual verification")
            throw OmniWritePolicy.pending
        }
        let lease = try checkpoint?.acquire()
        do {
            reservation = try lease?.reserve()
            writeLease = lease
            writePermit = permit
            let verifyLease = lease?.checkBeforeDispatch(reservation)
            let verifyPlan = store?.reviewRevisionCheck()
            writePermit?.setWriteCheck {
                try verifyPlan?()
                try verifyLease?()
            }
        } catch {
            requireVerification(error.localizedDescription)
            clearTimer()
            throw error
        }
        lastRecovery = nil
        if let checkpoint, let reservation, let operation {
            do {
                let detail = try OmniSyncRecovery(token: reservation, operation: operation, items: items)
                try detail.save(home: checkpoint.home)
                observation = detail
            } catch {
                // The mandatory opaque reservation remains authoritative even
                // with an unreadable supplementary file from a newer version.
                OmniWritePolicy.log.warning("Write detail unavailable, retaining opaque checkpoint")
            }
        }
        writing = true
        clearTimer()
    }

    func recordBatch(_ states: [UUID: OmniBatch.State]) {
        guard writing, let observation, let checkpoint else { return }
        do {
            let updated = try observation.recording(states)
            try updated.save(home: checkpoint.home, replacing: observation)
            self.observation = updated
        } catch { OmniWritePolicy.log.warning("Could not save partial batch observations") }
    }

    private func clearDetail(_ detail: OmniSyncRecovery?) {
        guard let detail, let checkpoint else { return }
        do { try detail.clear(home: checkpoint.home) }
        catch { OmniWritePolicy.log.warning("Stale write detail ignored") }
    }

    func endWrite() {
        // Verified success and explicit rejection both finish the reservation.
        // On uncertainty or shutdown, leave it in place across restarts.
        if !requiresRefresh, !stopped, let reservation {
            do {
                try writeLease?.clear(reservation)
                clearDetail(observation)
            }
            catch { requireVerification(error.localizedDescription) }
        }
        writePermit?.setWriteCheck(nil)
        writePermit = nil
        observation = nil
        reservation = nil
        writeLease = nil
        writing = false
        check()
    }

    private func requireVerification(_ reason: String? = nil) {
        requiresRefresh = true
        paused = true
        failure = reason ?? OmniWritePolicy.pending.message
        // A marker discovered on startup can belong to an active writer.
        // Only an actual failure belongs in this session's failure history.
        if let reason, Trigger.manual.permitted(options) { lastFailure = reason }
        OmniWritePolicy.log.warning("OmniFocus writes paused pending verification")
    }

    /// An already open detail window may discover a reservation left by a
    /// different process. Never clear it or unpause on a file event.
    func inspectCheckpoint() throws -> OmniSyncRecovery? {
        guard !writing, !stopped, Trigger.manual.permitted(options), let checkpoint else { return nil }
        do {
            guard let token = try checkpoint.pending() else { return nil }
            let lease = try checkpoint.acquire()
            defer { withExtendedLifetime(lease) {} }
            guard try lease.pending() == token else { throw OmniWriteCheckpoint.Policy.concurrent }
            if !requiresRefresh {
                requireVerification()
                clearTimer()
            }
            return try OmniSyncRecovery.read(home: checkpoint.home, token: token)
        } catch {
            if error.localizedDescription != OmniWriteCheckpoint.Policy.concurrent.message, !requiresRefresh {
                requireVerification(OmniWriteCheckpoint.Policy.unavailable.message)
                clearTimer()
            }
            throw error
        }
    }

    func cancel() {
        guard !stopped, let operation else { return }
        paused = requiresRefresh || options.refresh != .manual
        operation.cancel()
    }

    func plannerClosed() {
        guard !stopped, !options.background else { return }
        operation?.cancel()
        lastAttempt = nil
        clearTimer()
        // Closing the planner does not verify an uncertain remote mutation.
        guard !requiresRefresh else { return }
        failure = nil
        paused = false
    }

    /// An explicit task edit already performs its own verified full read-back.
    func wroteTask(_ outcome: OmniWriteback.Outcome) {
        switch outcome {
        case .saved: wroteVerified()
        case .needsRefresh(let reason):
            guard !stopped else { return }
            lastAttempt = now()
            requireVerification(reason)
            check()
        }
    }

    func wroteVerified() {
        guard !stopped, !requiresRefresh else { return }
        lastAttempt = now()
        requiresRefresh = false
        failure = nil
        lastFailure = nil
        paused = false
        check()
    }

    func stop() {
        permit.invalidate()
        stopped = true
        operation?.cancel()
        clearTimer()
    }

    private func clearTimer() {
        timer?.cancel()
        timer = nil
        if nextAttempt != nil { nextAttempt = nil }
    }

    private func begin(_ trigger: Trigger, onSuccess: @escaping (Summary) -> Void = { _ in }, onFailure: (() -> Void)? = nil) {
        clearTimer()
        reading = trigger
        failure = requiresRefresh ? OmniWritePolicy.pending.message : nil
        let request = read
        operation = Task { @MainActor [weak self] in
            defer { self?.finished() }
            do {
                try Task.checkCancellation()
                let lease = try self?.checkpoint?.acquire()
                // Hold the cross-process slot until the reader and reconciliation
                // are both done, including cancellation of a still-running script.
                defer { withExtendedLifetime(lease) {} }
                let pending = try lease?.pending()
                if pending != nil {
                    // Another instance can leave an unconfirmed write after
                    // this one has already loaded its preferences.
                    if self?.requiresRefresh == false {
                        self?.requireVerification()
                    }
                    guard trigger == .manual else { return }
                }
                let activePermit = self?.permit
                activePermit?.setWriteCheck(lease?.checkBeforeDispatch(pending))
                defer { activePermit?.setWriteCheck(nil) }
                let summary = try await request(trigger)
                try Task.checkCancellation()
                guard let self, !self.stopped, activePermit?.current == true else { return }
                guard try lease?.pending() == pending else { throw OmniWritePolicy.pending }
                if let pending, let checkpoint = self.checkpoint {
                    let detail = try? OmniSyncRecovery.read(home: checkpoint.home, token: pending)
                    try lease?.clear(pending)
                    self.lastRecovery = detail
                    self.clearDetail(detail)
                }
                self.lastAttempt = self.now()
                self.paused = false
                self.requiresRefresh = false
                self.failure = nil
                self.lastFailure = nil
                Desktop.log.info("OmniFocus refresh complete, tasks \(summary.tasks, privacy: .public)")
                onSuccess(summary)
            } catch {
                guard let self, !Task.isCancelled else { return }
                // Foreground-only mode preserves the original pause-on-error behavior.
                // Background failures are visible in Settings and retry at normal cadence.
                self.lastAttempt = self.now()
                self.failure = error.localizedDescription
                self.lastFailure = self.failure
                onFailure?()
                self.paused = self.paused || (!self.options.background && self.options.refresh != .manual)
                Desktop.log.error("OmniFocus refresh failed, paused \(self.paused, privacy: .public)")
            }
        }
    }

    private func finished() {
        companionRefreshing = false
        operation = nil
        reading = nil
        check()
    }
}
