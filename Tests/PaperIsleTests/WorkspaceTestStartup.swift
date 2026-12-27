import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
enum WorkspaceTestStartup {
    // Bound synchronous library creation and plan seeding as well as the
    // monitor, index and recognition startup across independent suites.
    // Each operation, including its own write/cancellation races, remains free.
    private static let startupLimit = 3
    private static let timeout = Duration.seconds(12)
    private static let interval = Duration.milliseconds(10)
    private static var starting = 0
    private static var waiting = [CheckedContinuation<Void, Never>]()

    private static func acquireStartup() async {
        if starting < startupLimit {
            starting += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    private static func releaseStartup() {
        if waiting.isEmpty { starting -= 1 }
        else { waiting.removeFirst().resume() }
    }

    private static func load(_ model: Workspace) async throws {
        try Task.checkCancellation()
        model.refresh()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while model.inProgress || model.busySearching || model.indexStatus == .working || model.recognition.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: interval)
        }
    }

    static func run<Input>(prepare: (WorkspaceFiles) throws -> Input,
                           operation: (Workspace, Input) async throws -> Void) async throws {
        await acquireStartup()
        var ownsStartup = true
        defer { if ownsStartup { releaseStartup() } }
        // Give other queued main-actor work a turn before loading this library.
        await Task.yield()
        try Task.checkCancellation()
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        let input = try prepare(files)
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        try await load(model)
        ownsStartup = false
        releaseStartup()
        try await operation(model, input)
    }
}
