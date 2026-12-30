import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import IsleCore

enum SettingsDiagnosticReadiness: String, Codable, Sendable {
    case loading, ready, invalid
}

enum SettingsDiagnosticStatus: String, Codable, Sendable {
    case enabled, disabled, managed, unavailable, busy
}

enum SettingsDiagnosticsPolicy {
    static let schemaVersion = 1
    static let snapshotName = "纸屿安全快照.json"
    static let title = "设置诊断与安全快照"
    static let explanation = "快照只包含本机界面、阅读和浏览偏好，不包含知识库路径、文档、任务、访问令牌或扩展授权。"
    static let export = "导出安全快照…"
    static let `import` = "导入安全快照…"
    static let exportMessage = "选择保存安全快照的位置。已有同名文件不会被覆盖。"
    static let importMessage = "选择纸屿导出的安全快照。导入前会先校验内容并显示变更范围。"
    static let unknown = "unknown"
    static let importReady = "已校验，确认后才会写入本机设置。"
    static let maxInputBytes = SettingsSnapshotPolicy.maxBytes
    static let snapshotSection = "安全快照"
    static let diagnosticsSection = "诊断状态"
    static let importTitle = "导入安全快照"
    static let confirmImport = "确认导入"
    static let cancel = "取消"
    static let noChanges = "没有设置变化。"
    static let importScope = "导入只替换列出的安全偏好，现有知识库、文档、任务、访问记录和扩展授权保持不变。"
    static let settingsLabel = "设置"
    static let librariesLabel = "知识库"
    static let mcpLabel = "MCP"
    static let omniLabel = "OmniFocus"
    static let calendarLabel = "Apple 日历"
    static let workspaceLabel = "工作区"
    static let ready = "已就绪"
    static let loading = "加载中"
    static let invalid = "不可用"
    static let enabled = "已启用"
    static let disabled = "未启用"
    static let busy = "正在处理"
    static let idle = "空闲"
    static let mcpManaged = "已由授权中心管理"
    static let invalidFile = "安全快照文件大小或类型无效。"
    static let existingFile = "目标文件已存在，为避免覆盖请换一个文件名。"
    static let exported = "已导出安全快照"
    static let imported = "已导入安全快照"
    static let codeMCPManaged = "mcp-managed"
    static let codeOmniEnabled = "omnifocus-enabled"
    static let codeOmniDisabled = "omnifocus-disabled"
    static let codeCalendarEnabled = "calendar-enabled"
    static let codeCalendarDisabled = "calendar-disabled"
    static let codeWorkspaceBusy = "workspace-busy"
}

struct SettingsDiagnosticReport: Codable, Equatable {
    let schemaVersion: Int
    let appVersion: String
    let build: String
    let settings: SettingsDiagnosticReadiness
    let libraryCount: Int
    let mountedCount: Int
    let mcp: SettingsDiagnosticStatus
    let omniFocus: SettingsDiagnosticStatus
    let appleCalendar: SettingsDiagnosticStatus
    let activeOperation: Bool
    let codes: [String]

    @MainActor init(workspace: Workspace) {
        schemaVersion = SettingsDiagnosticsPolicy.schemaVersion
        let info = Bundle.main.infoDictionary
        appVersion = (info?["CFBundleShortVersionString"] as? String).flatMap(Self.safeIdentifier) ?? SettingsDiagnosticsPolicy.unknown
        build = (info?["CFBundleVersion"] as? String).flatMap(Self.safeIdentifier) ?? SettingsDiagnosticsPolicy.unknown
        settings = workspace.settingsReadinessCode
        libraryCount = workspace.shelves.count
        mountedCount = workspace.local.mounts.count
        mcp = .managed
        omniFocus = workspace.omniEnabled ? .enabled : .disabled
        appleCalendar = workspace.calendarSync.config.enabled ? .enabled : .disabled
        activeOperation = workspace.inProgress || workspace.calendarSync.busy || workspace.omniWrites.busy
        var values = [workspace.settingsReadinessCode.rawValue, SettingsDiagnosticsPolicy.codeMCPManaged]
        values.append(workspace.omniEnabled ? SettingsDiagnosticsPolicy.codeOmniEnabled : SettingsDiagnosticsPolicy.codeOmniDisabled)
        values.append(workspace.calendarSync.config.enabled ? SettingsDiagnosticsPolicy.codeCalendarEnabled : SettingsDiagnosticsPolicy.codeCalendarDisabled)
        if workspace.inProgress { values.append(SettingsDiagnosticsPolicy.codeWorkspaceBusy) }
        codes = values.sorted()
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    private static func safeIdentifier(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 64,
              value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }) else { return nil }
        return value
    }
}

@MainActor
struct SettingsDiagnosticsView: View {
    @EnvironmentObject private var workspace: Workspace
    @UIState private var report: SettingsDiagnosticReport?
    @UIState private var error = ""
    @UIState private var pending: PendingImport?

    private struct PendingImport: Identifiable {
        let id = UUID()
        let data: Data
        let preview: SettingsSnapshotPreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PreferencesSurface.sectionGap) {
            Text(SettingsDiagnosticsPolicy.title).font(.title2.weight(.semibold))
            Text(SettingsDiagnosticsPolicy.explanation)
                .font(.callout).foregroundStyle(PreferencesSurface.secondary)
                .fixedSize(horizontal: false, vertical: true)
            statusBlock
            PreferencesBlock(SettingsDiagnosticsPolicy.snapshotSection) {
                HStack(spacing: PreferencesLayout.gap) {
                    Button(SettingsDiagnosticsPolicy.export, action: export)
                        .buttonStyle(PreferencesActionStyle())
                    Button(SettingsDiagnosticsPolicy.import, action: beginImport)
                        .buttonStyle(PreferencesActionStyle())
                }
                Text(SettingsDiagnosticsPolicy.importScope)
                    .font(.callout).foregroundStyle(PreferencesSurface.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            Spacer(minLength: .zero)
        }
        .onAppear { report = workspace.settingsDiagnostics() }
        .confirmationDialog(SettingsDiagnosticsPolicy.importTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { item in
            Button(SettingsDiagnosticsPolicy.confirmImport) { apply(item) }
            Button(SettingsDiagnosticsPolicy.cancel, role: .cancel) {}
        } message: { item in
            let sections = item.preview.changedSections.map(\.title).joined(separator: "、")
            Text(sections.isEmpty ? SettingsDiagnosticsPolicy.noChanges : "将更新 \(item.preview.changedCount) 个设置区段：\(sections)。\n\(SettingsDiagnosticsPolicy.importReady)")
        }
    }

    private var statusBlock: some View {
        let current = report ?? workspace.settingsDiagnostics()
        return PreferencesBlock(SettingsDiagnosticsPolicy.diagnosticsSection) {
            statusRow(SettingsDiagnosticsPolicy.settingsLabel, value: readinessTitle(current.settings))
            statusRow(SettingsDiagnosticsPolicy.librariesLabel, value: "\(current.libraryCount) 个已加载，\(current.mountedCount) 个挂载记录")
            statusRow(SettingsDiagnosticsPolicy.mcpLabel, value: current.mcp == .managed ? SettingsDiagnosticsPolicy.mcpManaged : current.mcp.rawValue)
            statusRow(SettingsDiagnosticsPolicy.omniLabel, value: current.omniFocus == .enabled ? SettingsDiagnosticsPolicy.enabled : SettingsDiagnosticsPolicy.disabled)
            statusRow(SettingsDiagnosticsPolicy.calendarLabel, value: current.appleCalendar == .enabled ? SettingsDiagnosticsPolicy.enabled : SettingsDiagnosticsPolicy.disabled)
            statusRow(SettingsDiagnosticsPolicy.workspaceLabel, value: current.activeOperation ? SettingsDiagnosticsPolicy.busy : SettingsDiagnosticsPolicy.idle)
            Text("应用 \(current.appVersion) · 构建 \(current.build)")
                .font(.caption).foregroundStyle(PreferencesSurface.secondary)
        }
    }

    private func statusRow(_ title: String, value: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(PreferencesSurface.secondary) }
    }

    private func readinessTitle(_ value: SettingsDiagnosticReadiness) -> String {
        switch value {
        case .ready: SettingsDiagnosticsPolicy.ready
        case .loading: SettingsDiagnosticsPolicy.loading
        case .invalid: SettingsDiagnosticsPolicy.invalid
        }
    }

    private func export() {
        error = ""
        do {
            let data = try workspace.makeSettingsSnapshot()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = SettingsDiagnosticsPolicy.snapshotName
            panel.message = SettingsDiagnosticsPolicy.exportMessage
            guard panel.runModal() == .OK, let url = panel.url else { return }
            guard !FileManager.default.fileExists(atPath: url.path) else { throw Problem(SettingsDiagnosticsPolicy.existingFile) }
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: Desktop.privateFileMode], ofItemAtPath: url.path)
            workspace.notify(SettingsDiagnosticsPolicy.exported)
        } catch let issue { error = issue.localizedDescription }
    }

    private func beginImport() {
        error = ""
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = SettingsDiagnosticsPolicy.importMessage
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue > 0, size.intValue <= SettingsDiagnosticsPolicy.maxInputBytes else {
                throw Problem(SettingsDiagnosticsPolicy.invalidFile)
            }
            let values = try Data(contentsOf: url, options: [.mappedIfSafe])
            let preview = try workspace.previewSettingsSnapshot(values)
            pending = PendingImport(data: values, preview: preview)
        } catch let issue { error = issue.localizedDescription }
    }

    private func apply(_ item: PendingImport) {
        error = ""
        pending = nil
        do {
            _ = try workspace.applySettingsSnapshot(item.data)
            report = workspace.settingsDiagnostics()
            workspace.notify(SettingsDiagnosticsPolicy.imported)
        } catch let issue { error = issue.localizedDescription }
    }
}
