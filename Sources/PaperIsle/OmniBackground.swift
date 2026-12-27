import AppKit
import SwiftUI
import IsleCore

extension Workspace {
    private var omniBlocked: Bool {
        planner.blocked(panel: panel, inProgress: inProgress)
    }

    func updateOmniRefresh() {
        let foreground = planner.foreground(applicationActive: NSApp?.isActive == true)
        omniRefresh.configure(extensions, foreground: foreground, blocked: omniBlocked)
    }

    /// Recheck the local permission at both ends of the automation call.
    /// Paths and permissions are never taken from a mounted library.
    func readOmni(_ trigger: OmniPlanSync.Trigger, reader: OmniPlanReader = OmniPlanReader()) async throws -> OmniPlanSync.Result {
        func checkAccess() throws {
            guard !omniBlocked else { throw CancellationError() }
            if trigger == .manual && omniRefresh.companionRefreshing {
                guard companionEnabled, (try? LocalState.read(from: files.settings).extensions?.sameOmniSettings(as: extensions)) == true
                else { throw ExtensionPreferences.unavailable }
            }
            if trigger == .automatic {
                guard (extensions.background || planner.foreground(applicationActive: NSApp?.isActive == true)),
                      (try? LocalState.read(from: files.settings).extensions?.sameOmniSettings(as: extensions)) == true else {
                    throw ExtensionPreferences.unavailable
                }
            }
        }

        try checkAccess()
        return try await OmniPlanSync.run(trigger, store: plans, preferences: { extensions }, reader: reader,
                                          permit: omniRefresh.permit, polling: omniRefresh.polling, recheck: checkAccess) {
            try checkAccess()
            taskLinks.reload()
            if let issue = taskLinks.issue { throw Problem(issue) }
            return taskLinks.items
        }
    }
}

/// Manual refresh here is scoped to a previously authorized background reader.
struct OmniRefreshStatusView: View {
    private enum UI {
        static let running = "正在读取 OmniFocus…", waiting = "等待当前操作结束"
        static let retry = "重新读取", refresh = "立即同步", paused = "自动读取已暂停"
        static let last = "上次成功 ", next = "下次 ", again = "下次重试 "
        static let separator = "  ·  ", lines = 2
        static let date = Date.FormatStyle.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))
    }

    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var plans: PlanStore

    init(model: Workspace) {
        sync = model.omniRefresh
        plans = model.plans
    }

    private var status: String {
        var parts = [String]()
        if let last = plans.lastSync {
            parts.append(UI.last + last.formatted(UI.date))
        }
        if sync.reading != nil { parts.append(UI.running) }
        else if sync.paused { parts.append(UI.paused) }
        else if let time = sync.nextAttempt {
            parts.append((sync.failure == nil ? UI.next : UI.again) + time.formatted(UI.date))
        } else { parts.append(UI.waiting) }
        return parts.joined(separator: UI.separator)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                if sync.reading != nil { ProgressView().controlSize(.small) }
                Text(status).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: MistLayout.gap)
                Button(sync.failure == nil ? UI.refresh : UI.retry) { sync.startManual() }
                    .controlSize(.small).disabled(!sync.canStartManual || plans.issue != nil)
            }
            if let error = sync.failure {
                Text(error).lineLimit(UI.lines).help(error).foregroundStyle(.red)
            }
        }.font(.callout)
    }
}
