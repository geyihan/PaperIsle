import Foundation
import Observation

enum FocusTimerMath {
    static let secondsPerMinute = 60

    /// Accumulate focus elapsed minutes strictly into local `actualMinutes`.
    /// Sessions under 1 minute are ignored; `estimatedMinutes` is never overwritten.
    static func accumulatedMinutes(existing: Int?, addedSeconds: Int) -> Int? {
        guard addedSeconds >= secondsPerMinute else { return nil }
        let added = addedSeconds / secondsPerMinute
        let base = min(PlanCapacitySettings.actualMinutesRange.upperBound, max(.zero, existing ?? .zero))
        return min(PlanCapacitySettings.actualMinutesRange.upperBound, base + added)
    }

    static func formatClock(_ totalSeconds: Int) -> String {
        let clamped = max(.zero, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > .zero {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// Isolated `@Observable` focus timer and session state mounted in the main window.
/// Per-second ticks update only this state without triggering `Workspace` or `PlanStore` refreshes.
@MainActor @Observable
final class FocusSessionState {
    enum Mode: Equatable {
        case stopwatch
        case countdown(minutes: Int)
    }

    let id = UUID()
    let taskID: UUID
    let reviewIdentity: UUID
    let returnFilter: PlanFilter
    let hasFocusScope: Bool
    let focusGroup: PlanGroup?
    var savingDaily = false
    let childDraft = FocusChildrenDraft()
    @ObservationIgnored private var verifiedScope: (version: UUID, enabled: Bool)?
    private(set) var mode: Mode = .stopwatch
    var running = false
    var elapsedSeconds = 0
    private(set) var bankedSeconds = Int.zero
    private(set) var sleepSeconds = Int.zero
    var message: String?
    @ObservationIgnored var onCountdownFinished: (() -> Void)?
    @ObservationIgnored private var sleepStart: ContinuousClock.Instant?
    @ObservationIgnored private var carry = Duration.zero
    var collapsed = false
    var noteDraft: String
    @ObservationIgnored var jot: FocusJotDraft?
    @ObservationIgnored private var taskPosition: Int?

    /// A running clock may redraw the rail every second. Cache only the
    /// position, never task content or authorization. Check the live identity
    /// even at the cached position after reorders and repeating occurrences.
    func liveTask(in store: PlanStore) -> PlanItem? {
        let rows = store.items
        if let index = taskPosition, rows.indices.contains(index), rows[index].id == taskID {
            let value = rows[index]
            return !value.missing && value.reviewIdentity == reviewIdentity ? value : nil
        }
        taskPosition = rows.firstIndex { $0.id == taskID }
        guard let index = taskPosition else { return nil }
        let value = rows[index]
        return !value.missing && value.reviewIdentity == reviewIdentity ? value : nil
    }
    @ObservationIgnored private var baseNote: String
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(item: PlanItem, returnFilter: PlanFilter, focusGroup: PlanGroup? = nil) {
        self.taskID = item.id
        self.reviewIdentity = item.reviewIdentity
        self.returnFilter = returnFilter
        self.focusGroup = focusGroup
        hasFocusScope = true
        self.noteDraft = item.note
        self.baseNote = item.note
    }

    init(resuming value: FocusResume) {
        taskID = value.taskID
        reviewIdentity = value.identity
        hasFocusScope = value.scope != nil
        focusGroup = nil
        returnFilter = value.scope?.filter ?? PlanFilter(scope: .day)
        baseNote = value.original
        noteDraft = value.draft
        mode = value.countdown.map { .countdown(minutes: $0) } ?? .stopwatch
        elapsedSeconds = value.elapsed
        bankedSeconds = value.banked
        sleepSeconds = value.sleep
        message = FocusPolicy.resumed
    }

    func checkpoint() -> FocusResume {
        let minutes: Int?
        if case .countdown(let count) = mode { minutes = count } else { minutes = nil }
        return FocusResume(schema: FocusPolicy.version, taskID: taskID, identity: reviewIdentity,
                           original: baseNote, draft: noteDraft, elapsed: elapsedSeconds,
                           banked: bankedSeconds, countdown: minutes, sleep: sleepSeconds,
                           scope: hasFocusScope ? FocusReturnScope(returnFilter) : nil)
    }

    /// Rebuild the directory only when the plan or extension changes. The
    /// caller still verifies the live task, session and permit on every use.
    func validateMaterialScope(_ model: Workspace, item: PlanItem) throws {
        guard hasFocusScope else { throw FocusPolicy.unverifiedScope }
        guard returnFilter.source == nil || returnFilter.source == item.origin
        else { throw PlanWorkScope.outside }
        guard returnFilter.selected.isEmpty || focusGroup == model.plans.preferences.group
        else { throw FocusPolicy.unverifiedScope }
        let version = model.plans.generation
        let enabled = model.omniEnabled
        if let verifiedScope, verifiedScope.version == version, verifiedScope.enabled == enabled { return }
        let catalog = enabled ? model.plans.catalog : nil
        let work = try model.plans.preferences.workScope.resolve(catalog: catalog)
        let customer = try returnFilter.customerResolution(in: catalog, work: work)
        if let tag = customer?.tagID { try catalog?.checkTagSelection([tag]) }
        guard work.includes(item), customer?.includes(item) != false else { throw PlanWorkScope.outside }
        verifiedScope = (version, enabled)
    }

    var hasPendingDraft: Bool { pendingSeconds > .zero || sleepSeconds > .zero || noteDraft != baseNote }

    private var roundLimit: Int {
        switch mode {
        case .stopwatch: FocusPolicy.maxSeconds
        case .countdown(let minutes): minutes * FocusTimerMath.secondsPerMinute
        }
    }

    var displayedSeconds: Int {
        if case .countdown = mode { return max(.zero, roundLimit - max(.zero, elapsedSeconds)) }
        return elapsedSeconds
    }

    var countdownFinished: Bool {
        if case .countdown = mode { return elapsedSeconds >= roundLimit }
        return false
    }

    var pendingSeconds: Int {
        bankedSeconds + min(FocusPolicy.maxSeconds - bankedSeconds, max(.zero, elapsedSeconds))
    }

    var pendingMinutes: Int { pendingSeconds / FocusTimerMath.secondsPerMinute }

    func start(at now: ContinuousClock.Instant = .now) {
        guard !running, !countdownFinished, sleepSeconds == .zero, sleepStart == nil,
              pendingSeconds < FocusPolicy.maxSeconds else { return }
        message = nil
        running = true
        lastTick = now
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, let self, self.running else { return }
                self.advance(to: .now)
            }
        }
    }

    // One monotonic clock. Tick frequency affects repaint only. Preserve partial seconds across pause.
    func advance(to now: ContinuousClock.Instant) {
        guard running, let lastTick, now >= lastTick else { return }
        self.lastTick = now
        let delta = carry + lastTick.duration(to: now)
        let seconds = delta.components.seconds
        carry = delta - .seconds(seconds)
        credit(Int(seconds))
    }

    private func credit(_ seconds: Int) {
        guard seconds > .zero, !countdownFinished else { return }
        let limit = min(roundLimit, FocusPolicy.maxSeconds - bankedSeconds)
        let elapsed = min(limit, max(.zero, elapsedSeconds))
        elapsedSeconds = elapsed + min(seconds, limit - elapsed)
        if elapsedSeconds == limit {
            halt()
            carry = .zero
            if countdownFinished { onCountdownFinished?() }
        }
    }

    private func halt() {
        lastTick = nil
        running = false
        ticker?.cancel()
        ticker = nil
    }

    func pause(at now: ContinuousClock.Instant = .now) {
        advance(to: now)
        halt()
    }

    func reset(to newMode: Mode) {
        guard mode != newMode, sleepStart == nil, sleepSeconds == .zero else { return }
        if case .countdown(let minutes) = newMode,
           !(1...FocusPolicy.customRound.upperBound).contains(minutes) { return }
        pause()
        bankRound()
        mode = newMode
    }

    private func bankRound() {
        bankedSeconds = pendingSeconds
        elapsedSeconds = .zero
        message = nil
    }

    func nextRound() {
        guard countdownFinished else { return }
        halt()
        bankRound()
    }

    func prepareForSleep(at now: ContinuousClock.Instant = .now) {
        guard running else { return }
        pause(at: now)
        if !countdownFinished { sleepStart = now }
    }

    func finishSleep(at now: ContinuousClock.Instant = .now) {
        guard let start = sleepStart else { return }
        sleepStart = nil
        let seconds = Int(max(.zero, start.duration(to: now).components.seconds))
        sleepSeconds = min(FocusPolicy.maxSeconds, seconds)
        message = FocusPolicy.wake
        collapsed = false
    }

    func resolveSleep(include: Bool) {
        let seconds = sleepSeconds
        sleepSeconds = .zero
        message = nil
        if include { credit(seconds) }
    }

    func stop() { pause() }

    func save(to store: PlanStore, recordTime: Bool) throws {
        if recordTime { pause() }
        guard let current = store.items.first(where: {
            $0.id == taskID && !$0.missing && $0.reviewIdentity == reviewIdentity
        }) else {
            throw PlanArchivePolicy.stale
        }
        var next = current
        let noteEdited = noteDraft != baseNote
        if noteEdited {
            guard current.note == baseNote else {
                throw PlanArchivePolicy.stale
            }
            next.note = noteDraft
        }
        if recordTime,
           let updatedMinutes = FocusTimerMath.accumulatedMinutes(
               existing: current.actualMinutes,
               addedSeconds: pendingSeconds
           ) {
            next.actualMinutes = updatedMinutes
        }
        if next != current {
            try store.save(next, replacing: current)
        }
        if noteEdited {
            baseNote = noteDraft
        }
        if recordTime {
            elapsedSeconds = .zero
            bankedSeconds = .zero
            carry = .zero
        }
    }
}
