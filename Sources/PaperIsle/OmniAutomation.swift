import Foundation
import os
import OSLog
import IsleCore

/// One queue across planner windows, task links, status reads and writes.
/// Cancellation can withdraw a queued job but cannot interrupt a sent mutation.
enum OmniAutomation {
    private static let lane = DispatchQueue(label: Policy.subsystem + ".omni.automation", qos: .userInitiated)

    // JS Date stores integral milliseconds. A round trip through Foundation
    // can otherwise shift a value just below the original millisecond.
    enum Clock {
        private static let scale: TimeInterval = 1_000
        static func normalized(_ date: Date) throws -> Date {
            try PlanPolicy.validateDate(date)
            return Date(timeIntervalSince1970: (date.timeIntervalSince1970 * scale).rounded() / scale)
        }

        static func encode<T: Encodable>(_ value: T, limitError: Problem = PlanPolicy.invalid) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                try PlanPolicy.validateDate(date)
                var field = encoder.singleValueContainer()
                try field.encode(Int64((date.timeIntervalSince1970 * scale).rounded()))
            }
            let bytes = try encoder.encode(value)
            guard bytes.count <= OmniFocusScript.inputLimit else { throw limitError }
            return bytes
        }
    }

    // A permission change invalidates already queued work even if the extension
    // is immediately re-enabled. This token never grants access by itself.
    struct Permit: Sendable {
        typealias WriteCheck = @Sendable () throws -> Void
        let identity = UUID()
        private let valid = OSAllocatedUnfairLock(initialState: true)
        private let writeCheck = OSAllocatedUnfairLock(initialState: WriteCheck?.none)
        private let settingsHome: URL?
        private let settings: ExtensionPreferences

        init(settingsHome: URL? = nil, settings: ExtensionPreferences = .init()) {
            self.settingsHome = settingsHome
            self.settings = settings
        }

        var current: Bool { valid.withLock { $0 } }
        func invalidate() {
            valid.withLock { $0 = false }
            setWriteCheck(nil)
        }

        func setWriteCheck(_ check: WriteCheck?) { writeCheck.withLock { $0 = check } }
        fileprivate var reservedCheck: WriteCheck? { writeCheck.withLock { $0 } }

        func checkSettings() throws {
            guard let settingsHome else { return }
            guard settings.enabled.contains(.omniFocus) else { throw ExtensionPreferences.unavailable }
            try settings.checkOmniSettings(in: LocalArchiveFile<SettingsWriteLease>(home: settingsHome).read())
        }

        /// Only the local commit holds the settings lease. Never keep it
        /// over host I/O: revocation must remain possible during automation.
        func withMergeAccess(_ commit: () throws -> Void) throws {
            let lock = try settingsHome.map { try SettingsWriteLease.acquire(home: $0) }
            defer { withExtendedLifetime(lock) {} }
            try checkSettings()
            try reservedCheck?()
            if let lock, let settingsHome { try SettingsWriteLease.check(lock, home: settingsHome) }
            try Task.checkCancellation()
            guard current else { throw CancellationError() }
            try commit()
        }

        @MainActor func scoped<T: Sendable>(_ operation: @MainActor () async throws -> T) async throws -> T {
            try await OmniAutomation.$scope.withValue(self, operation: operation)
        }
    }

    @TaskLocal private static var scope: Permit?
    @TaskLocal private static var dispatchChecks: [@Sendable () throws -> Void] = []

    enum Request: Sendable {
        case standard, taskWrite

        var cancellation: any Error {
            switch self {
            case .standard: CancellationError()
            case .taskWrite: TaskNotCreated("任务请求已取消，未发送到 OmniFocus。")
            }
        }
    }

    /// Run all enclosing checks on the serial lane, including on a subsequent
    /// read-back. Never forward a disk error containing paths to the caller.
    @MainActor static func checkingBeforeDispatch<T: Sendable>(
        _ check: @escaping @Sendable () throws -> Void, operation: @MainActor () async throws -> T
    ) async rethrows -> T {
        try await $dispatchChecks.withValue(dispatchChecks + [check], operation: operation)
    }

    static func perform(_ request: Request = .standard,
                        _ operation: @escaping @Sendable () throws -> Data) async throws -> Data {
        let queued = ContinuousClock.now
        let permit = scope
        // Pin this operation's reservation. A queued request must not
        // accidentally validate against a subsequent write's token.
        let reservedCheck = permit?.reservedCheck
        let checks = dispatchChecks
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        @Sendable func verify() throws {
            guard !cancelled.withLock({ $0 }) else { throw request.cancellation }
            guard permit?.current != false else { throw TaskNotCreated("授权已变更，未发送请求。") }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.async {
                    do {
                        try verify()
                        do {
                            for check in checks { try check() }
                            try reservedCheck?()
                            try permit?.checkSettings()
                        } catch { throw TaskNotCreated("来源或授权核对失败，未发送请求。") }
                        try verify()
                    } catch {
                        OmniFocusScript.log.debug("Automation request withdrawn before dispatch")
                        continuation.resume(throwing: error)
                        return
                    }
                    // A cancellation from the transport itself cannot prove non-delivery.
                    let start = ContinuousClock.now
                    let result = Result { try operation() }
                    let wait = queued.duration(to: start)
                    let run = start.duration(to: .now)
                    OmniFocusScript.log.debug("Automation queue \(String(describing: wait), privacy: .public), bridge \(String(describing: run), privacy: .public)")
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

/// A hit saves at most one automatic snapshot. IDs, titles, notes and grant
/// state are never transmitted by the probe. A miss requires a full read.
struct OmniPollingHint: Decodable, Equatable, Sendable {
    let tasks, projects, folders, tags: Int
    let modified: Int64
    let inbox: Int

    private enum Policy {
        static let output = 1024
        static let timeout = Duration.seconds(10)
    }

    func matches(_ catalog: OmniCatalog, inboxCount: Int) -> Bool {
        guard tasks > .zero, tasks == catalog.taskIDs.count, projects == catalog.projects.count,
              folders == catalog.folders.count, tags == catalog.tags?.count, inboxCount == inbox,
              let states = catalog.completionStates, states.count == tasks,
              states.values.allSatisfy({ $0.modified != nil }), modified > .zero,
              modified == states.values.compactMap(\.modified).max() else { return false }
        return true
    }

    static let query = #"""
    (() => {
        const list = flattenedTasks
        if (list.length > \#(PlanPolicy.maxRemote + OmniCatalog.maxProjects)) return null
        let modified = 0, tasks = 0, inbox = 0
        for (let i = 0; i < list.length; i++) {
            const row = list[i]
            if (row.project != null) continue
            if (!row.modified) return null
            modified = Math.max(modified, row.modified.getTime())
            tasks++
            if (row.containingProject == null) inbox++
        }
        return JSON.stringify({tasks,projects:flattenedProjects.length,folders:flattenedFolders.length,
            tags:flattenedTags.length,modified,inbox})
    })()
    """#
    static func probe() async throws -> Self? {
        let output = try await OmniAutomation.perform {
            try OmniFocusScript.run(Data("{}".utf8), source: OmniPlanReaderScript.wrapper(query),
                                    timeout: Policy.timeout, outputLimit: Policy.output)
        }
        return try? JSONDecoder().decode(Self.self, from: output)
    }
}

@MainActor
final class OmniPollingWindow {
    private var baseline: UUID?

    func record(_ generation: UUID) { baseline = generation }

    /// Consume even on errors. A second poll, process restart or local edit
    /// must force a full read regardless of fingerprint collisions.
    func consume(_ generation: UUID) -> Bool {
        defer { baseline = nil }
        return generation == baseline
    }
}
