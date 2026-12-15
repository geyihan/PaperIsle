import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 应用级定时读取")
struct OmniRefreshControllerTests {
    private enum Fixture {
        static let cadence = OmniRefresh.five
        static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let timeout = Duration.seconds(5)
        static let unavailable = Problem("测试读取暂时失败")
        static let saved = PlanItem(title: "核对项目", origin: .omniFocus, remoteID: "testTask")
        static let missedIntervals = 4
        static let second = TimeInterval(1)

        static var manual: ExtensionPreferences {
            var result = ExtensionPreferences()
            result.set(.omniFocus, enabled: true)
            return result
        }

        static func timed(background: Bool = true) throws -> ExtensionPreferences {
            var preferences = ExtensionPreferences()
            preferences.set(.omniFocus, enabled: true)
            try preferences.setRefresh(cadence)
            try preferences.setBackground(background)
            return preferences
        }
    }

    /// A cancelled script may still be running. Keep the first read suspended
    /// until explicitly released so cancellation cannot masquerade as completion.
    @MainActor private final class Driver {
        var now = Fixture.start
        var holdNext = false
        var failNext = false
        private(set) var calls = [OmniPlanSync.Trigger]()
        private(set) var cancelled = [OmniPlanSync.Trigger]()
        private(set) var waiting: CheckedContinuation<Void, Never>?

        func controller(checkpoint: OmniWriteCheckpoint? = nil) -> OmniRefreshController {
            OmniRefreshController(now: { self.now }, checkpoint: checkpoint) { trigger in
                self.calls.append(trigger)
                if self.holdNext {
                    self.holdNext = false
                    await withCheckedContinuation { self.waiting = $0 }
                }
                if Task.isCancelled {
                    self.cancelled.append(trigger)
                    throw CancellationError()
                }
                if self.failNext {
                    self.failNext = false
                    throw Fixture.unavailable
                }
                return OmniPlanSync.Result(tasks: .zero, projects: .zero, folders: .zero)
            }
        }

        func release() {
            let continuation = waiting
            waiting = nil
            continuation?.resume()
        }
    }

    /// Only wait for actor turns. No real timer or OmniFocus installation is needed.
    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + Fixture.timeout
        while !ready() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Problem("调度器未到达预期状态") }
            await Task.yield()
        }
    }

    @Test func backgroundStartsWithoutAPlannerAndCoalescesMissedTicks() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        #expect(driver.calls == [.automatic])
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))

        driver.now.addTimeInterval(interval - Fixture.second)
        controller.configure(options, foreground: true, blocked: false)
        controller.check()
        controller.configure(options, foreground: false, blocked: false)
        #expect(controller.reading == nil)
        #expect(driver.calls == [.automatic])

        driver.now.addTimeInterval(interval * TimeInterval(Fixture.missedIntervals))
        controller.check()
        controller.check()
        try await waitUntil { driver.calls.count > 1 && controller.reading == nil }
        #expect(driver.calls == [.automatic, .automatic])
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))
    }

    @Test func timerFiresWithoutViewUpdatesAndSchedulesTheNextRead() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { driver.calls.count == 1 && controller.reading == nil }
        controller.configure(options, foreground: false, blocked: true)
        // Schedule a short remainder, then advance only the injected wall clock.
        // No check(), activation or view callback can drive the second read.
        let remainder = Fixture.second / 10
        driver.now.addTimeInterval(interval - remainder)
        controller.configure(options, foreground: false, blocked: false)
        #expect(controller.reading == nil && controller.nextAttempt != nil)
        driver.now.addTimeInterval(remainder + Fixture.second)
        try await waitUntil { driver.calls.count > 1 && controller.reading == nil }
        #expect(driver.calls == [.automatic, .automatic])
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))
    }

    @Test func manualOnlyAndLegacyForegroundReadsCannotBecomeBackgroundReads() async throws {
        let driver = Driver(), foreground = try Fixture.timed(background: false)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(ExtensionPreferences(), foreground: true, blocked: false)
        controller.startManual()
        #expect(controller.reading == nil)
        var manual = foreground
        try manual.setRefresh(.manual)
        controller.configure(manual, foreground: true, blocked: false)
        controller.check()
        #expect(controller.nextAttempt == nil && controller.reading == nil)
        controller.configure(foreground, foreground: false, blocked: false)
        controller.check()
        #expect(controller.reading == nil && driver.calls.isEmpty)

        controller.configure(foreground, foreground: true, blocked: false)
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        controller.configure(foreground, foreground: false, blocked: false)
        controller.plannerClosed()
        driver.now.addTimeInterval(try #require(foreground.refresh.interval))
        controller.check()
        #expect(controller.reading == nil && driver.calls == [.automatic])
    }

    @Test("切换 Apple 智能不中断、不重发已获授权的 OmniFocus 读取")
    func writingToolsLeaveAutomaticReadsAlone() async throws {
        let driver = Driver()
        var options = try Fixture.timed()
        let controller = driver.controller()
        defer { controller.stop(); driver.release() }
        driver.holdNext = true
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { driver.waiting != nil }
        options.set(.appleIntelligence, enabled: true)
        controller.configure(options, foreground: false, blocked: false)
        driver.release()
        try await waitUntil { controller.reading == nil }
        let next = try #require(controller.nextAttempt)
        driver.now.addTimeInterval(Fixture.second)
        options.set(.appleIntelligence, enabled: false)
        controller.configure(options, foreground: false, blocked: false)
        #expect(controller.nextAttempt == next && controller.reading == nil)
        #expect(driver.calls == [.automatic] && driver.cancelled.isEmpty)
    }

    @Test func closingPlannerDoesNotInterruptOrDuplicateAnAuthorizedBackgroundRead() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let controller = driver.controller()
        defer { controller.stop(); driver.release() }
        driver.holdNext = true
        controller.configure(options, foreground: true, blocked: false)
        try await waitUntil { driver.waiting != nil }
        controller.configure(options, foreground: false, blocked: false)
        controller.plannerClosed()
        controller.check()
        controller.startManual()
        #expect(controller.reading == .automatic)
        driver.release()
        try await waitUntil { controller.reading == nil }
        #expect(driver.calls == [.automatic])
        #expect(driver.cancelled.isEmpty && controller.failure == nil)
    }

    @Test func editBlocksTheFirstReadAndResumesOnlyAfterCancelledTransportReturns() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let controller = driver.controller()
        defer { controller.stop(); driver.release() }
        driver.holdNext = true
        controller.configure(options, foreground: false, blocked: true)
        controller.check()
        #expect(controller.reading == nil && driver.calls.isEmpty)
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { driver.waiting != nil }
        controller.configure(options, foreground: false, blocked: true)
        controller.configure(options, foreground: false, blocked: false)
        controller.check()
        await Task.yield()
        #expect(driver.calls == [.automatic] && controller.reading == .automatic)
        driver.release()
        try await waitUntil { driver.calls.count > 1 && controller.reading == nil }
        #expect(driver.cancelled == [.automatic])
        #expect(driver.calls == [.automatic, .automatic])
        #expect(!controller.paused && controller.failure == nil)
    }

    @Test func backgroundFailureRetriesOnlyAfterInterval() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop() }
        driver.failNext = true
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        #expect(controller.failure != nil && !controller.paused)
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))
        controller.check()
        #expect(controller.reading == nil)
        driver.now.addTimeInterval(interval)
        controller.check()
        try await waitUntil { driver.calls.count > 1 && controller.reading == nil }
        #expect(driver.calls == [.automatic, .automatic])
        #expect(controller.failure == nil)
    }

    @Test func explicitCancellationPausesUntilManualSuccessWhichRestartsTheInterval() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop(); driver.release() }
        driver.holdNext = true
        controller.configure(options, foreground: true, blocked: false)
        try await waitUntil { driver.waiting != nil }
        controller.cancel()
        driver.release()
        try await waitUntil { controller.reading == nil }
        driver.now.addTimeInterval(interval)
        controller.check()
        #expect(controller.paused && controller.nextAttempt == nil)
        #expect(controller.reading == nil && driver.cancelled == [.automatic])
        var confirmed = false
        driver.failNext = true
        controller.startManual { _ in confirmed = true }
        try await waitUntil { controller.reading == nil && driver.calls.count > 1 }
        #expect(!confirmed && controller.failure != nil)
        #expect(controller.paused && controller.nextAttempt == nil)
        controller.startManual { _ in confirmed = true }
        try await waitUntil { confirmed && controller.reading == nil }
        #expect(!controller.paused && controller.failure == nil)
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))
        #expect(driver.calls == [.automatic, .manual, .manual])
    }

    @Test func verifiedWriteCountsAsRefreshAndUnverifiedWriteRequiresManualReconciliation() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(options, foreground: true, blocked: true)
        controller.wroteTask(.saved(Fixture.saved))
        controller.configure(options, foreground: false, blocked: false)
        #expect(controller.reading == nil && driver.calls.isEmpty)
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))

        controller.configure(options, foreground: true, blocked: true)
        controller.wroteTask(.needsRefresh(OmniWritePolicy.reconcile))
        controller.configure(options, foreground: false, blocked: false)
        controller.plannerClosed()
        driver.now.addTimeInterval(interval)
        controller.check()
        #expect(controller.paused && controller.failure == OmniWritePolicy.reconcile)
        #expect(controller.nextAttempt == nil && driver.calls.isEmpty)
        controller.startManual()
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        #expect(driver.calls == [.manual])
        #expect(!controller.paused && controller.failure == nil)
    }

    @Test func directCompletionReservesTimerUntilVerifiedReadBack() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let interval = try #require(options.refresh.interval)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(options, foreground: true, blocked: false)
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        try controller.beginWrite(.completion)
        #expect(controller.nextAttempt == nil)
        driver.now.addTimeInterval(interval)
        controller.check()
        controller.startManual()
        #expect(throws: Problem.self) { try controller.beginWrite(.completion) }
        #expect(controller.reading == nil)
        controller.wroteTask(.saved(Fixture.saved))
        controller.endWrite()
        #expect(driver.calls == [.automatic])
        #expect(controller.nextAttempt == driver.now.addingTimeInterval(interval))
    }

    @Test func uncertainCompletionRequiresFreshDataEvenAfterPlannerReopens() async throws {
        let driver = Driver(), options = try Fixture.timed(background: false)
        let controller = driver.controller()
        defer { controller.stop() }
        controller.configure(options, foreground: false, blocked: false)
        try controller.beginWrite(.completion)
        controller.wroteTask(.needsRefresh(OmniWritePolicy.verify))
        controller.endWrite()
        controller.plannerClosed()
        controller.configure(options, foreground: true, blocked: false)
        #expect(controller.paused && controller.failure == OmniWritePolicy.verify)
        controller.configure(ExtensionPreferences(), foreground: true, blocked: false)
        #expect(controller.failure == nil)
        controller.configure(options, foreground: true, blocked: false)
        #expect(controller.reading == nil && controller.requiresRefresh)
        #expect(throws: Problem.self) { try controller.beginWrite(.completion) }
        driver.failNext = true
        controller.startManual()
        try await waitUntil { controller.reading == nil }
        #expect(controller.requiresRefresh && controller.paused)
        controller.startManual()
        try await waitUntil { controller.reading == nil }
        #expect(driver.calls == [.manual, .manual])
        #expect(!controller.requiresRefresh && !controller.paused && controller.failure == nil)
        try controller.beginWrite(.completion)
        controller.endWrite()
    }

    @Test func unverifiedWriteSurvivesRestartAndOnlySuccessfulManualReadReleasesIt() async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let checkpoint = OmniWriteCheckpoint(home: home)
        let driver = Driver(), options = try Fixture.timed()
        let first = driver.controller(checkpoint: checkpoint)
        try first.beginWrite(.editor)
        let marker = try #require(try checkpoint.pending())
        first.wroteTask(.needsRefresh(OmniWritePolicy.verify))
        first.endWrite()
        first.stop()
        let next = driver.controller(checkpoint: checkpoint)
        defer { next.stop() }
        next.configure(options, foreground: true, blocked: false)
        #expect(next.requiresRefresh && next.paused && next.reading == nil)
        #expect(next.failure == OmniWritePolicy.pending.message && next.lastFailure == nil)
        #expect(throws: Problem.self) { try next.beginWrite(.editor) }
        #expect(throws: Problem.self) { try next.beginWrite(.completion) }
        driver.failNext = true
        next.startManual()
        try await waitUntil { next.reading == nil }
        #expect(next.requiresRefresh && next.paused)
        #expect(try checkpoint.pending() == marker)
        next.startManual()
        try await waitUntil { next.reading == nil }
        #expect(!next.requiresRefresh && !next.paused && driver.calls == [.manual, .manual])
        #expect(try checkpoint.pending() == nil)
        do {
            let lease = try checkpoint.acquire()
            let newToken = try lease.reserve()
            #expect(throws: Problem.self) { try lease.clear(marker) }
            try lease.clear(newToken)
        }
        try next.beginWrite(.editor)
        #expect(try checkpoint.pending() != nil)
        next.wroteTask(.saved(Fixture.saved))
        next.endWrite()
        #expect(try checkpoint.pending() == nil)
    }

    @Test func invalidCheckpointBlocksExternalWritesWithoutOverwritingTheFile() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let file = home.appending(path: OmniWriteCheckpoint.Policy.file)
        let bad = Data(Fixture.saved.title.utf8)
        try bad.write(to: file)
        let driver = Driver(), controller = driver.controller(checkpoint: .init(home: home))
        defer { controller.stop() }
        controller.configure(try Fixture.timed(), foreground: true, blocked: false)
        #expect(controller.requiresRefresh && controller.paused && controller.reading == nil)
        #expect(throws: Problem.self) { try controller.beginWrite(.editor) }
        #expect(try Data(contentsOf: file) == bad)
    }

    @Test func unsafeLeaseFileCannotRedirectOrReplaceLocalData() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let checkpoint = OmniWriteCheckpoint(home: home)
        let lock = home.appending(path: OmniWriteCheckpoint.Policy.lockName)
        let target = home.appending(path: UUID().uuidString)
        try Data().write(to: target)
        try fs.createSymbolicLink(at: lock, withDestinationURL: target)
        #expect(throws: Problem.self) { _ = try checkpoint.acquire() }
        #expect(try Data(contentsOf: target).isEmpty)
        try fs.removeItem(at: lock)
        let bad = Data(Fixture.saved.title.utf8)
        try bad.write(to: lock)
        #expect(throws: Problem.self) { _ = try checkpoint.acquire() }
        #expect(try Data(contentsOf: lock) == bad)
        #expect(try checkpoint.pending() == nil)
    }

    @Test func replacedArchiveDirectoryCannotRedirectLeaseCreation() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let moved = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let archive = try LocalArchiveFile<OmniWriteCheckpoint.Policy>(home: home)
        try fs.moveItem(at: home, to: moved)
        defer { try? fs.removeItem(at: moved) }
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        #expect(throws: Problem.self) { _ = try archive.acquireOmniWriteLock() }
        #expect(try fs.contentsOfDirectory(atPath: home.path).isEmpty)
        #expect(try fs.contentsOfDirectory(atPath: moved.path).isEmpty)
    }

    @Test func peerCannotAcknowledgeAnActiveWriterAndCancelledReadKeepsLeaseUntilExit() async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let checkpoint = OmniWriteCheckpoint(home: home)
        let driver = Driver(), writer = driver.controller(checkpoint: checkpoint)
        let peer = driver.controller(checkpoint: checkpoint)
        defer { writer.stop(); peer.stop(); driver.release() }
        writer.configure(Fixture.manual, foreground: true, blocked: false)
        peer.configure(Fixture.manual, foreground: true, blocked: false)
        try writer.beginWrite(.editor)
        let token = try #require(try checkpoint.pending())
        #expect(peer.canStartManual && !peer.requiresRefresh)
        #expect(throws: Problem.self) { try peer.beginWrite(.editor) }
        peer.startManual()
        try await waitUntil { peer.reading == nil }
        #expect(peer.lastFailure == OmniWriteCheckpoint.Policy.concurrent.message)
        #expect(driver.calls.isEmpty)
        #expect(try checkpoint.pending() == token)
        writer.wroteTask(.needsRefresh(OmniWritePolicy.verify))
        writer.endWrite()
        driver.holdNext = true
        peer.startManual()
        try await waitUntil { driver.waiting != nil }
        #expect(peer.requiresRefresh && peer.paused)
        peer.cancel()
        #expect(!peer.canStartManual)
        #expect(throws: Problem.self) { _ = try checkpoint.acquire() }
        driver.release()
        try await waitUntil { peer.reading == nil }
        #expect(peer.requiresRefresh && peer.paused && peer.canStartManual)
        #expect(try checkpoint.pending() == token)
        peer.startManual()
        try await waitUntil { peer.reading == nil }
        #expect(!peer.requiresRefresh && peer.canStartManual && peer.lastFailure == nil)
        #expect(try checkpoint.pending() == nil)
        let fresh = driver.controller(checkpoint: checkpoint)
        defer { fresh.stop() }
        fresh.configure(Fixture.manual, foreground: true, blocked: false)
        try fresh.beginWrite(.completion)
        fresh.endWrite()
        #expect(try checkpoint.pending() == nil)
    }

    @Test func manualCancellationKeepsUncertainWriteVisibleAndRecoveryAvailable() async throws {
        let driver = Driver(), controller = driver.controller()
        defer { controller.stop(); driver.release() }
        #expect(!controller.canStartManual)
        controller.configure(Fixture.manual, foreground: true, blocked: true)
        #expect(!controller.canStartManual)
        controller.startManual()
        #expect(controller.reading == nil)
        controller.configure(Fixture.manual, foreground: true, blocked: false)
        #expect(controller.canStartManual)
        try controller.beginWrite(.editor)
        #expect(!controller.canStartManual)
        controller.wroteTask(.needsRefresh(OmniWritePolicy.verify))
        controller.endWrite()
        driver.holdNext = true
        controller.startManual()
        try await waitUntil { driver.waiting != nil }
        controller.cancel()
        driver.release()
        try await waitUntil { controller.reading == nil }
        controller.plannerClosed()
        controller.configure(Fixture.manual, foreground: true, blocked: false)
        #expect(controller.paused && controller.requiresRefresh && controller.canStartManual)
        #expect(controller.failure == OmniWritePolicy.pending.message)
        #expect(controller.lastFailure == OmniWritePolicy.verify)
        controller.startManual()
        try await waitUntil { controller.reading == nil }
        #expect(!controller.paused && !controller.requiresRefresh && controller.canStartManual)
        #expect(controller.failure == nil && controller.lastFailure == nil)
        controller.stop()
        #expect(!controller.canStartManual)
    }

    @Test func lastFailureRemainsUntilRecoveryOrRevocation() async throws {
        let driver = Driver(), controller = driver.controller()
        defer { controller.stop() }
        controller.configure(Fixture.manual, foreground: true, blocked: false)
        driver.failNext = true
        controller.startManual()
        try await waitUntil { controller.reading == nil }
        controller.plannerClosed()
        #expect(controller.failure == nil && controller.lastFailure == Fixture.unavailable.message)
        controller.wroteTask(.saved(Fixture.saved))
        #expect(controller.lastFailure == nil)
        driver.failNext = true
        controller.startManual()
        try await waitUntil { controller.reading == nil }
        #expect(controller.lastFailure == Fixture.unavailable.message)
        controller.configure(ExtensionPreferences(), foreground: false, blocked: false)
        #expect(controller.failure == nil && controller.lastFailure == nil && !controller.canStartManual)
    }

    @Test func foregroundFailureStaysPausedUntilPlannerCloses() async throws {
        let driver = Driver(), options = try Fixture.timed(background: false)
        let controller = driver.controller()
        defer { controller.stop() }
        driver.failNext = true
        controller.configure(options, foreground: true, blocked: false)
        try await waitUntil { !driver.calls.isEmpty && controller.reading == nil }
        #expect(controller.paused && controller.failure != nil)
        driver.now.addTimeInterval(try #require(options.refresh.interval))
        controller.check()
        #expect(controller.nextAttempt == nil && controller.reading == nil)
        controller.configure(options, foreground: false, blocked: false)
        controller.plannerClosed()
        controller.configure(options, foreground: true, blocked: false)
        try await waitUntil { driver.calls.count > 1 && controller.reading == nil }
        #expect(driver.calls == [.automatic, .automatic])
        #expect(!controller.paused && controller.failure == nil)
    }

    @Test func revocationAndTerminationDiscardInFlightReads() async throws {
        let driver = Driver(), options = try Fixture.timed()
        let controller = driver.controller()
        defer { controller.stop(); driver.release() }
        driver.holdNext = true
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { driver.waiting != nil }
        controller.configure(ExtensionPreferences(), foreground: false, blocked: false)
        driver.release()
        try await waitUntil { controller.reading == nil }
        #expect(driver.cancelled == [.automatic])
        #expect(controller.nextAttempt == nil)

        driver.holdNext = true
        controller.configure(options, foreground: false, blocked: false)
        try await waitUntil { driver.waiting != nil }
        controller.stop()
        driver.release()
        try await waitUntil { driver.cancelled.count > 1 && controller.reading == nil }
        controller.configure(options, foreground: true, blocked: false)
        controller.check()
        controller.startManual()
        #expect(controller.reading == nil && controller.nextAttempt == nil)
        #expect(driver.calls == [.automatic, .automatic])
    }
}
