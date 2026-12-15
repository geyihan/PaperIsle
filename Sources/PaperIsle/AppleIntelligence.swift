import AppKit
import IsleCore
import OSLog
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

private struct AppleWritingEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var appleWritingEnabled: Bool {
        get { self[AppleWritingEnabledKey.self] }
        set { self[AppleWritingEnabledKey.self] = newValue }
    }
}

/// Writing Tools is an interactive system service. Availability of the
/// separately callable language model does not gate that service.
struct AppleIntelligenceStatus: Equatable, Sendable {
    enum Tools: Equatable, Sendable {
        case available, unsupportedSystem, unavailable

        var label: String {
            switch self {
            case .available: AppleWritingUI.available
            case .unsupportedSystem: "需要 macOS 15.2 或更高版本"
            case .unavailable: "暂不可用，请检查系统设置中的 Apple 智能与 Siri。"
            }
        }
    }

    enum Model: Equatable, Sendable {
        case available, unsupportedSystem, ineligible, disabled, preparing, unsupportedLanguage, unknown

        var label: String {
            switch self {
            case .available: AppleWritingUI.available
            case .unsupportedSystem: "需要 macOS 26 或更高版本"
            case .ineligible: "当前设备环境不支持直接调用"
            case .disabled: "Apple 智能未启用"
            case .preparing: "模型尚未就绪"
            case .unsupportedLanguage: "模型暂不支持简体中文"
            case .unknown: "无法确定模型状态"
            }
        }
    }

    let tools: Tools
    let model: Model

    @MainActor static func writingTools() -> Tools {
        guard #available(macOS 15.2, *) else { return .unsupportedSystem }
        return NSWritingToolsCoordinator.isWritingToolsAvailable ? .available : .unavailable
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    static func classify(_ state: SystemLanguageModel.Availability, chinese: @autoclosure () -> Bool) -> Model {
        switch state {
        case .available: return chinese() ? .available : .unsupportedLanguage
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .ineligible
            case .appleIntelligenceNotEnabled: return .disabled
            case .modelNotReady: return .preparing
            @unknown default: return .unknown
            }
        @unknown default: return .unknown
        }
    }
    #endif

    @MainActor static func detect() -> Self {
        let tools = writingTools()
        guard #available(macOS 26.0, *) else { return Self(tools: tools, model: .unsupportedSystem) }
        #if canImport(FoundationModels)
        let local = SystemLanguageModel.default
        let model = classify(local.availability, chinese: local.supportsLocale(AppleWritingPolicy.chinese))
        return Self(tools: tools, model: model)
        #else
        return Self(tools: tools, model: .unknown)
        #endif
    }
}

struct AppleIntelligenceSettings: View {
    private enum UI {
        static let check = "重新检测"
        static let systemTools = "系统写作工具"
        static let localModel = "设备端模型 · 简体中文"
        static let note = "纸屿只检测设备端模型的状态。文档摘要和专题整理仍由你单独确认调用 Codex。"
    }

    @UIState private var status: AppleIntelligenceStatus?
    @UIState private var checkedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                Text(UI.systemTools).fontWeight(.medium)
                if let status {
                    Text(status.tools.label).foregroundStyle(status.tools == .available ? Ink.accent : Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let checkedAt {
                    Text(checkedAt, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                Button(UI.check) { refresh() }.controlSize(.small)
            }
            if let status { line(UI.localModel, status.model.label, available: status.model == .available) }
            Divider()
            Text(UI.note).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func line(_ label: String, _ value: String, available: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
            Text(label).fixedSize()
            Spacer()
            Text(value).foregroundStyle(available ? Ink.accent : Ink.secondary)
                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }.font(.callout)
    }

    private func refresh() {
        let snapshot = AppleIntelligenceStatus.detect()
        status = snapshot
        checkedAt = .now
        Desktop.log.info("Apple capabilities checked, tools=\(snapshot.tools == .available), model=\(snapshot.model == .available)")
    }
}
