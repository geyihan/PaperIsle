import AppIntents
import SwiftUI
import IsleCore

/// Only action names are discoverable. No task entity, title, note, project
/// name or search index is exposed to the system.
enum CompanionAction: String, AppEnum {
    case today, status, task, project, perspective, focus
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "纸屿入口")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .today: "今日任务", .status: "同步状态", .task: "任务与资料",
        .project: "项目工作台", .perspective: "自定义透视", .focus: "专注预览"
    ]

    func route(identifier: String?) throws -> OmniCompanionRoute {
        let id = identifier ?? ""
        let target: OmniCompanionRoute?
        switch self {
        case .today, .status:
            guard id.isEmpty else { throw PlanPolicy.invalid }
            target = .init(dashboard: self == .today ? .today : .status)
        case .task: target = .init(taskID: id)
        case .focus: target = .init(purpose: .focus, id: id)
        case .project: target = .init(purpose: .workbench, id: id)
        case .perspective: target = .init(perspectiveID: id)
        }
        guard let target, let url = URL(string: target.address), OmniCompanionRoute(url) == target else {
            throw PlanPolicy.invalid
        }
        return target
    }
}

struct PaperIsleNavigationIntent: AppIntent {
    static let title: LocalizedStringResource = "打开纸屿计划"
    static let openAppWhenRun = true
    // Keep this off in SwiftPM bundles until a signed, metadata-bearing
    // package passes installed-system discovery and launch tests.
    #if PAPERISLE_VERIFIED_APP_INTENTS
    static let isDiscoverable = true
    #else
    static let isDiscoverable = false
    #endif

    @Parameter(title: "入口") var action: CompanionAction
    @Parameter(title: "目标标识（今日任务与同步状态留空）") var identifier: String?
    static var parameterSummary: some ParameterSummary {
        Summary("打开纸屿 \(\.$action) \(\.$identifier)")
    }

    @MainActor func perform() async throws -> some IntentResult {
        let target = try action.route(identifier: identifier)
        guard Self.isDiscoverable, Bundle.main.bundleIdentifier == Policy.subsystem,
              let url = URL(string: target.address) else { throw ExtensionPreferences.unavailable }
        // Pin delivery to this bundle, even if another app claims the URL scheme.
        try Task.checkCancellation()
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL,
                                              configuration: NSWorkspace.OpenConfiguration())
        return .result()
    }
}

struct CompanionShortcutsView: View {
    @UIState private var feedback: String?
    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("快捷指令").font(.headline)
            Text(PaperIsleNavigationIntent.isDiscoverable ? "原生动作已启用。" :
                "此构建未启用原生动作。将只读链接粘贴到快捷指令的「打开 URL」操作。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("复制今日任务链接") { copy(.today) }
                Button("复制同步状态链接") { copy(.status) }
            }
            if let feedback { Text(feedback).font(.caption) }
        }
    }

    private func copy(_ page: OmniCompanionRoute.Dashboard) {
        let url = OmniCompanionRoute(dashboard: page).address
        feedback = OmniShortcut.writeToClipboard(url) ? OmniShortcut.copied : OmniShortcut.failed
    }
}
