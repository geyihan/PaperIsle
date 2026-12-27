import AppKit
import Foundation
import IsleCore
import OSLog

/// The probe always uses the read-only wrapper, including on first focus.
enum OmniWindowCommand: Sendable {
    case probe, contentTree, windowFocus
    var feature: OmniCapabilities.Feature {
        switch self {
        case .probe: .window
        case .contentTree: .contentTree
        case .windowFocus: .windowFocus
        }
    }
    var source: String {
        switch self {
        case .probe: OmniTaskWriteScript.program(OmniWindowPolicy.probe)
        case .contentTree: OmniTaskWriteScript.program(OmniWindowTasks.expression)
        case .windowFocus: OmniWindowFocus.program
        }
    }
    var limit: Int { self == .contentTree ? OmniWindowPolicy.outputLimit : OmniFocusScript.outputLimit }
}

/// Observations expire with the process, version, plan or permit. The window
/// itself is deliberately rechecked by each script, even after a cache hit.
@MainActor
final class OmniWindowAccess {
    struct Host: Equatable, Sendable {
        let url: URL
        let pid: pid_t
        let build: String
        static func current() throws -> Host {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: OmniFocusScript.bundleID)
            guard apps.count == 1, let app = apps.first, !app.isTerminated, let url = app.bundleURL,
                  let build = Bundle(url: url)?.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String,
                  !build.isEmpty else { throw OmniWindowPolicy.host }
            return Host(url: url, pid: app.processIdentifier, build: build)
        }
    }

    struct Observation {
        let host: Host
        let version: UUID
        let permit: OmniAutomation.Permit
        let capabilities: OmniCapabilities
        let observed = ContinuousClock.now

        func matches(_ candidate: Host, _ revision: UUID, now: ContinuousClock.Instant = .now) -> Bool {
            permit.current && host == candidate && version == revision && observed.duration(to: now) < OmniWindowPolicy.lifetime
        }
    }

    private var cached: Observation?
    private var busy = false

    func perform(_ command: OmniWindowCommand, input: Data,
                 model: Workspace, permit: OmniAutomation.Permit, verify: () throws -> Void) async throws -> Data {
        guard !busy else { throw OmniWindowPolicy.inProgress }
        busy = true
        defer { busy = false }
        let host = try Host.current()
        let version = model.plans.generation
        let stamp = MaterialReviewStamp(model, customer: nil)
        let files = model.files
        func check() throws {
            try Task.checkCancellation()
            guard permit.current, stamp.enabled, model.companionEnabled, model.plans.generation == version,
                  model.plans.issue == nil, !model.inProgress, !model.omniWrites.busy, model.omniRefresh.reading == nil,
                  !model.omniRefresh.requiresRefresh, try Host.current() == host else { throw OmniWindowPolicy.changed }
            try verify()
            try stamp.checkAccess(files)
        }
        let checkPlan = model.plans.reviewRevisionCheck()
        func send(_ action: OmniWindowCommand, _ data: Data) async throws -> Data {
            try check()
            let pending = OmniAutomation.Permit()
            let bytes = try await withTaskCancellationHandler {
                try await permit.scoped {
                    try await OmniAutomation.perform {
                        _ = try OmniActionPlugin.validateHost(host.url)
                        try checkPlan()
                        try stamp.checkAccess(files)
                        guard try Host.current() == host, permit.current, pending.current else { throw OmniWindowPolicy.changed }
                        let result = try OmniFocusScript.run(data, source: action.source,
                            timeout: OmniPerspectivePolicy.timeout, outputLimit: action.limit)
                        try checkPlan()
                        return result
                    }
                }
            } onCancel: { pending.invalidate() }
            try check()
            return bytes
        }
        return try await execute(command, input: input, host: host, version: version, permit: permit, send: send)
    }

    func execute(_ command: OmniWindowCommand, input: Data, host: Host, version: UUID, permit: OmniAutomation.Permit,
                 send: (OmniWindowCommand, Data) async throws -> Data) async throws -> Data {
        do {
            guard command != .probe, permit.current else { throw OmniWindowPolicy.changed }
            try Task.checkCancellation()
            if cached?.permit.identity != permit.identity || cached?.matches(host, version) != true {
                let result = try await send(.probe, JSONEncoder().encode(true))
                let caps = try JSONDecoder().decode(OmniCapabilities.self, from: result)
                cached = Observation(host: host, version: version, permit: permit, capabilities: caps)
            }
            guard permit.current, let caps = cached?.capabilities, caps.supports(.window), caps.supports(command.feature) else {
                throw OmniWindowPolicy.host
            }
            try Task.checkCancellation()
            return try await send(command, input)
        } catch {
            cached = nil
            OmniFocusScript.log.warning("Window request unavailable or stale")
            throw error
        }
    }
}

enum OmniWindowPolicy {
    static let lifetime = Duration.seconds(30)
    static let outputLimit = Policy.maxRecord
    static let host = Problem("请在 OmniFocus 中保留一个可用的文稿窗口，并检查自动化权限。")
    static let changed = Problem("窗口、任务或工作范围已变化，请重新核对。")
    static let inProgress = Problem("正在核对 OmniFocus 窗口。")
    static let probe = #"""
    function () {
        try {
            const windows = document.windows
            if (windows.length !== 1) return JSON.stringify({window:false})
            const w = windows[0]
            return JSON.stringify({window:true,windowFocus:'focus' in w,
                contentTree:!!(w.content && w.content.rootNode),
                folderSelection:!!(w.selection && w.selection.folders)})
        } catch (_) { return JSON.stringify({}) }
    }
    """#
}
