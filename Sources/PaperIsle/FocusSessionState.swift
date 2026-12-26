import Foundation
import Observation

enum FocusTimerMath {
    static let secondsPerMinute = 60

    /// Accumulate focus elapsed minutes strictly into local `actualMinutes`.
    /// Sessions under 1 minute are ignored; `estimatedMinutes` is never overwritten.
    static func accumulatedMinutes(existing: Int?, addedSeconds: Int) -> Int? {
        guard addedSeconds >= secondsPerMinute else { return nil }
        let added = addedSeconds / secondsPerMinute
        let base = max(.zero, existing ?? .zero)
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
    var mode: Mode = .stopwatch
    var running = false
    var elapsedSeconds = 0
    var collapsed = false
    var noteDraft: String
    @ObservationIgnored private var baseNote: String
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(item: PlanItem, returnFilter: PlanFilter) {
        self.taskID = item.id
        self.reviewIdentity = item.reviewIdentity
        self.returnFilter = returnFilter
        self.noteDraft = item.note
        self.baseNote = item.note
    }

    var displayedSeconds: Int {
        switch mode {
        case .stopwatch:
            return elapsedSeconds
        case .countdown(let minutes):
            return max(.zero, minutes * FocusTimerMath.secondsPerMinute - elapsedSeconds)
        }
    }

    var countdownFinished: Bool {
        if case .countdown(let minutes) = mode {
            return elapsedSeconds >= minutes * FocusTimerMath.secondsPerMinute
        }
        return false
    }

    var pendingMinutes: Int {
        elapsedSeconds / FocusTimerMath.secondsPerMinute
    }

    func start() {
        guard !running else { return }
        running = true
        lastTick = .now
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.running else { return }
                self.advance(to: .now)
                if self.countdownFinished {
                    self.pause()
                    return
                }
            }
        }
    }

    // A delayed run loop must not turn a long interval into a single tick.
    private func advance(to now: ContinuousClock.Instant) {
        guard let lastTick else { return }
        let seconds = lastTick.duration(to: now).components.seconds
        guard seconds > .zero else { return }
        self.lastTick = lastTick.advanced(by: .seconds(seconds))
        elapsedSeconds += Int(seconds)
        if case .countdown(let minutes) = mode {
            elapsedSeconds = min(elapsedSeconds, minutes * FocusTimerMath.secondsPerMinute)
        }
    }

    func pause() {
        advance(to: .now)
        lastTick = nil
        running = false
        ticker?.cancel()
        ticker = nil
    }

    func reset(to newMode: Mode) {
        pause()
        mode = newMode
        elapsedSeconds = 0
    }

    func stop() {
        pause()
    }

    func save(to store: PlanStore, recordTime: Bool) throws {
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
               addedSeconds: elapsedSeconds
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
            elapsedSeconds = 0
        }
    }
}
