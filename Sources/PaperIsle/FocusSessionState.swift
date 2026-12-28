import Foundation
import Observation
import OSLog

enum FocusTimerMath {
    static let secondsPerMinute = 60
    static let tick = Duration.seconds(1)
    static let attosecondsPerMillisecond = Duration.milliseconds(1).components.attoseconds
    static let longestInterval = Duration.seconds(PlanPolicy.latest.timeIntervalSince(PlanPolicy.earliest))

    /// Legacy whole-minute projection only. New saves retain seconds and their dates.
    static func accumulatedMinutes(existing: Int?, addedSeconds: Int) -> Int? {
        guard addedSeconds >= secondsPerMinute else { return nil }
        let added = addedSeconds / secondsPerMinute
        let base = min(PlanCapacitySettings.actualMinutesRange.upperBound, max(.zero, existing ?? .zero))
        return min(PlanCapacitySettings.actualMinutesRange.upperBound, base + added)
    }

    static func formatClock(_ totalSeconds: Int) -> String {
        let clamped = max(.zero, totalSeconds)
        let (allMinutes, seconds) = clamped.quotientAndRemainder(dividingBy: secondsPerMinute)
        let (hours, minutes) = allMinutes.quotientAndRemainder(dividingBy: PlanClock.minutesPerHour)
        if hours > .zero {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// Project the monotonic clock onto a common millisecond timeline. A pause never
/// gets shifted by a fraction of a second carried over from the previous run.
private struct FocusRecording {
    private typealias P = PlanWorkPolicy
    private(set) var id: UUID
    private(set) var spans: [PlanWorkSpan]
    private var origin: (instant: ContinuousClock.Instant, milliseconds: Int)?
    private var cursor: Int?

    init(resuming value: FocusResume? = nil) {
        id = value?.work?.id ?? value?.pendingID ?? UUID()
        spans = value?.work?.spans ?? []
        cursor = value?.sleepStartedAt.flatMap { P.milliseconds($0) }
    }

    var cursorDate: Date? { cursor.map(Self.date) }
    var datedMilliseconds: Int { spans.reduce(Int.zero) { $0 + $1.milliseconds } }

    private static func date(_ milliseconds: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(milliseconds) / TimeInterval(P.millisecondsPerSecond))
    }

    private func timestamp(at instant: ContinuousClock.Instant) throws -> Int {
        guard let origin, instant >= origin.instant else { throw FocusPolicy.unavailable }
        let offset = origin.instant.duration(to: instant)
        guard offset <= FocusTimerMath.longestInterval else { throw FocusPolicy.unavailable }
        let parts = offset.components
        let delta = Int(parts.seconds) * P.millisecondsPerSecond
            + Int(parts.attoseconds / FocusTimerMath.attosecondsPerMillisecond)
        let result = origin.milliseconds + delta
        try PlanPolicy.validateDate(Self.date(result))
        return result
    }

    mutating func begin(at instant: ContinuousClock.Instant, wallTime: Date?) throws {
        guard spans.count < P.maxSpansPerSession else { throw FocusPolicy.saveBeforeContinuing }
        if origin == nil || wallTime != nil {
            let start = wallTime ?? .now
            try PlanPolicy.validateDate(start)
            guard let milliseconds = P.milliseconds(start) else { throw FocusPolicy.unavailable }
            origin = (instant, milliseconds)
        }
        cursor = try timestamp(at: instant)
    }

    func elapsed(to instant: ContinuousClock.Instant) throws -> Int {
        guard let cursor else { throw FocusPolicy.unavailable }
        return try timestamp(at: instant) - cursor
    }

    mutating func append(milliseconds: Int) {
        // Pre-upgrade sleep decisions have no wall-clock timestamp.
        guard milliseconds > .zero, let cursor else { return }
        let start = Self.date(cursor)
        let end = Self.date(cursor + milliseconds)
        if let previous = spans.last, previous.end == start {
            spans[spans.count - 1] = PlanWorkSpan(start: previous.start, end: end)
        } else {
            spans.append(PlanWorkSpan(start: start, end: end))
        }
        self.cursor = cursor + milliseconds
    }

    func work(seconds: Int) -> PlanWorkSession? {
        guard seconds > .zero else { return nil }
        let dated = datedMilliseconds / P.millisecondsPerSecond
        return PlanWorkSession(id: id, kind: .focus, spans: spans, undatedSeconds: seconds - dated)
    }

    mutating func didSave() {
        id = UUID()
        spans.removeAll()
        cursor = nil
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
    @ObservationIgnored private var carryMilliseconds = Int.zero
    @ObservationIgnored private var recording = FocusRecording()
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
        recording = FocusRecording(resuming: value)
        carryMilliseconds = recording.datedMilliseconds % PlanWorkPolicy.millisecondsPerSecond
        message = FocusPolicy.resumed
    }

    /// The shared archive cannot see a running or paused, unsaved session.
    /// Resolve sleep first. A break between two intervals is free for a manual entry.
    func conflicts(with manual: PlanWorkSession) -> Bool {
        if sleepSeconds > .zero || sleepStart != nil { return true }
        if running { advance(to: .now) }
        return manual.spans.contains { proposed in
            recording.spans.contains { $0.start < proposed.end && proposed.start < $0.end }
        }
    }

    func checkpoint() -> FocusResume {
        let minutes: Int?
        if case .countdown(let count) = mode { minutes = count } else { minutes = nil }
        return FocusResume(schema: FocusPolicy.version, taskID: taskID, identity: reviewIdentity,
                           original: baseNote, draft: noteDraft, elapsed: elapsedSeconds,
                           banked: bankedSeconds, countdown: minutes, sleep: sleepSeconds,
                           scope: hasFocusScope ? FocusReturnScope(returnFilter) : nil,
                           work: recording.work(seconds: pendingSeconds),
                           sleepStartedAt: sleepSeconds > .zero ? recording.cursorDate : nil,
                           pendingID: pendingSeconds == .zero && sleepSeconds > .zero ? recording.id : nil)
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

    func start(at now: ContinuousClock.Instant = .now, wallTime: Date? = nil) {
        guard !running, !countdownFinished, sleepSeconds == .zero, sleepStart == nil,
              pendingSeconds < FocusPolicy.maxSeconds else { return }
        do {
            try recording.begin(at: now, wallTime: wallTime)
        } catch {
            message = error.localizedDescription
            return
        }
        message = nil
        running = true
        lastTick = now
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: FocusTimerMath.tick) } catch { return }
                guard !Task.isCancelled, let self, self.running else { return }
                self.advance(to: .now)
            }
        }
    }

    // One monotonic clock. Tick frequency affects repaint only. Preserve partial seconds across pause.
    func advance(to now: ContinuousClock.Instant) {
        guard running, let lastTick, now >= lastTick else { return }
        self.lastTick = now
        do {
            credit(milliseconds: try recording.elapsed(to: now))
        } catch {
            halt()
            message = error.localizedDescription
            PlanArchivePolicy.log.error("Invalid focus time, paused with existing work retained")
        }
    }

    private func credit(milliseconds: Int) {
        guard milliseconds > .zero, !countdownFinished else { return }
        let scale = PlanWorkPolicy.millisecondsPerSecond
        let limit = min(roundLimit, FocusPolicy.maxSeconds - bankedSeconds)
        let elapsed = min(limit, max(.zero, elapsedSeconds))
        let credited = min(milliseconds, (limit - elapsed) * scale - carryMilliseconds)
        recording.append(milliseconds: credited)
        let delta = carryMilliseconds + credited
        elapsedSeconds = elapsed + delta / scale
        carryMilliseconds = delta % scale
        if elapsedSeconds == limit {
            halt()
            carryMilliseconds = .zero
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
        if include { credit(milliseconds: seconds * PlanWorkPolicy.millisecondsPerSecond) }
    }

    func stop() { pause() }

    func save(to store: PlanStore, recordTime: Bool) throws {
        if recordTime {
            pause()
            guard sleepSeconds == .zero, sleepStart == nil else { throw FocusPolicy.sleepUnresolved }
        }
        guard let current = store.items.first(where: {
            $0.id == taskID && !$0.missing && $0.reviewIdentity == reviewIdentity
        }) else {
            throw PlanArchivePolicy.stale
        }
        var next = current
        let noteEdited = noteDraft != baseNote
        if noteEdited {
            guard current.note == baseNote || current.note == noteDraft else {
                throw PlanArchivePolicy.stale
            }
            next.note = noteDraft
        }
        if recordTime, let work = recording.work(seconds: pendingSeconds) {
            try next.recordWork(work)
        }
        if next != current {
            try store.save(next, replacing: current)
        }
        if noteEdited {
            baseNote = noteDraft
        }
        if recordTime {
            if pendingSeconds > .zero {
                PlanArchivePolicy.log.info("Committed focus record or confirmed matching replay")
            }
            recording.didSave()
            elapsedSeconds = .zero
            bankedSeconds = .zero
            carryMilliseconds = .zero
        }
    }
}
