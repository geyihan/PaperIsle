import AppKit
import CryptoKit
import Darwin
import IsleCore
import OSLog
import Security
import SwiftUI

/// Only the resource sealed into this build may be handed to the host.
/// Never accept an external file, custom URL, or an installation directory.
struct OmniTimerPlugin: Decodable, Sendable {
    static let key = "PaperIsleOmniTimer"
    static let maximumBytes = 1024 * 1024
    static let maximumFieldBytes = 255
    private static let headerStart = Data("/*".utf8)
    private static let headerEnd = Data("*/".utf8)
    private struct Action: Decodable {
        static let kind = "action"
        static let expectedTargets = ["omnifocus"]
        let type, identifier, version: String
        let targets: [String]
    }
    static let invalid = Problem("内置计时插件缺失或校验失败，请检查纸屿安装包。")
    static let unavailable = Problem("未找到可用的 OmniFocus 4。请检查 Mac 版 OmniFocus 4 Pro 是否已安装。")
    static let failed = Problem("无法打开插件，请检查 OmniFocus 的安装和可用状态。")
    enum Host {
        static let team = "34YW5XSRB7"
        static let major = "4"
        static let versionKey = "CFBundleShortVersionString"
    }
    static let identifierPattern = #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#
    static let digestPattern = #"^[0-9a-f]{64}$"#
    static let hostRequirement = "anchor apple generic and identifier \"" + OmniFocusScript.bundleID + "\""
    static let filePattern = #"^[\p{L}\p{N}_-]+\.omnifocusjs$"#
    static let versionPattern = #"^[0-9]+(\.[0-9]+){1,2}$"#
    let file: String
    let identifier: String
    let version: String
    let sha256: String

    static func manifest(_ info: [String: Any]?) throws -> Self {
        guard let data = info?[key] as? [String: String],
              data.values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= maximumFieldBytes }),
              let bytes = try? JSONEncoder().encode(data),
              let plugin = try? JSONDecoder().decode(Self.self, from: bytes),
              plugin.file.wholeMatch(of: try Regex(filePattern)) != nil,
              plugin.version.wholeMatch(of: try Regex(versionPattern)) != nil,
              plugin.identifier.wholeMatch(of: try Regex(identifierPattern)) != nil,
              plugin.sha256.wholeMatch(of: try Regex(digestPattern)) != nil else { throw invalid }
        return plugin
    }

    func verifiedURL(in resources: URL?) throws -> URL {
        guard let resources, resources.isFileURL else { throw Self.invalid }
        let url = resources.appending(component: file)
        let folder = open(resources.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw Self.invalid }
        defer { close(folder) }
        let fd = openat(folder, file, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Self.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size > 0, info.st_size <= Self.maximumBytes,
              let data = try? handle.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256,
              data.starts(with: Self.headerStart),
              let end = data.range(of: Self.headerEnd, in: Self.headerStart.count..<data.count),
              let action = try? JSONDecoder().decode(Action.self, from: data[Self.headerStart.count..<end.lowerBound]),
              action.type == Action.kind, action.targets == Action.expectedTargets,
              action.identifier == identifier, action.version == version
        else { throw Self.invalid }
        return url
    }

    static func supportsHost(_ version: String) -> Bool {
        guard let pattern = try? Regex(versionPattern), version.wholeMatch(of: pattern) != nil else { return false }
        return version.split(separator: ".").first == Substring(Host.major)
    }

    static func validateHost(_ url: URL?) throws -> URL {
        var signing: CFDictionary?
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags()
        guard let url, url.isFileURL, let bundle = Bundle(url: url),
              bundle.bundleIdentifier == OmniFocusScript.bundleID,
              let version = bundle.object(forInfoDictionaryKey: Host.versionKey) as? String, supportsHost(version),
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(hostRequirement as CFString, flags, &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signing) == errSecSuccess,
              (signing as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String == Host.team
        else { throw unavailable }
        return url
    }
}

@MainActor
final class OmniTimerInstaller: ObservableObject {
    enum State: Equatable {
        case ready, opening, forwarded, cancelled, failed(String)
    }
    typealias Handoff = @MainActor (URL, URL) async throws -> Void
    @Published private(set) var state: State = .ready
    let plugin: OmniTimerPlugin?
    private let resources: URL?
    private let host: @MainActor () async throws -> URL
    private let handoff: Handoff
    private var request: Task<Void, Never>?

    convenience init() {
        self.init(plugin: try? OmniTimerPlugin.manifest(Bundle.main.infoDictionary),
                  resources: Bundle.main.resourceURL, host: {
            let target = NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID)
            return try await Task.detached(priority: .userInitiated) {
                try OmniTimerPlugin.validateHost(target)
            }.value
        }, handoff: { file, app in
            let running = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init())
            guard running.bundleIdentifier == OmniFocusScript.bundleID else { throw OmniTimerPlugin.failed }
        })
    }

    init(plugin: OmniTimerPlugin?, resources: URL?, host: @escaping @MainActor () async throws -> URL,
         handoff: @escaping Handoff) {
        self.plugin = plugin
        self.resources = resources
        self.host = host
        self.handoff = handoff
    }

    func start() {
        guard request == nil, state != .opening else { return }
        request = Task {
            defer { request = nil }
            await begin()
        }
    }

    func cancelPending() {
        request?.cancel()
    }

    func begin() async {
        guard state != .opening else { return }
        state = .opening
        do {
            try Task.checkCancellation()
            guard let plugin else { throw OmniTimerPlugin.invalid }
            let app = try await host()
            try Task.checkCancellation()
            let url = try await Task.detached(priority: .userInitiated) { [resources] in
                try plugin.verifiedURL(in: resources)
            }.value
            // Once the host accepts the file, only OmniFocus can cancel installation.
            try Task.checkCancellation()
            try await handoff(url, app)
            state = .forwarded
            Desktop.log.info("Timer plugin handed to OmniFocus, installation unconfirmed")
        } catch is CancellationError {
            state = .cancelled
        } catch let error as CocoaError where error.code == .userCancelled {
            state = .cancelled
        } catch {
            let reason = (error as? Problem)?.message
            let publicMessages = [OmniTimerPlugin.invalid.message, OmniTimerPlugin.unavailable.message]
            state = .failed(publicMessages.first(where: { $0 == reason }) ?? OmniTimerPlugin.failed.message)
            Desktop.log.error("Timer plugin handoff failed")
        }
    }
}

struct OmniTimerPanel: View {
    private enum UI {
        static let title = "可选插件"
        static let name = "客户工时"
        static let version = "内置版本 "
        static let install = PreferencesLabel.install
        static let opening = "正在打开…"
        static let hint = "在 OmniFocus 中计时、暂停、补录和汇总。工时保留在插件内，无需开启任务同步。"
        static let guide = "在 OmniFocus 中选择安装位置并确认。已安装时可在「自动化 → 配置」中核对版本和设置快捷键。"
        static let forwarded = "已交给 OmniFocus，安装结果请在「自动化 → 配置」中核对。"
        static let cancelled = "已取消打开。"
    }
    @ObservedObject var installer: OmniTimerInstaller

    var body: some View {
        PreferencesBlock(UI.title) {
            HStack {
                Label(UI.name, systemImage: "stopwatch").fontWeight(.medium)
                if let plugin = installer.plugin {
                    Text(UI.version + plugin.version).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(installer.state == .opening ? UI.opening : UI.install) {
                    installer.start()
                }.disabled(installer.state == .opening || installer.plugin == nil).themedPrimary()
            }
            Text(UI.hint).fixedSize(horizontal: false, vertical: true)
            Group {
                switch installer.state {
                case .ready, .opening:
                    if installer.plugin == nil { Text(OmniTimerPlugin.invalid.message).foregroundStyle(.red) }
                    else { Text(UI.guide) }
                case .forwarded: Text(UI.forwarded)
                case .cancelled: Text(UI.cancelled)
                case .failed(let message): Text(message).foregroundStyle(.red)
                }
            }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
