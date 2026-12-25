import Foundation
import IsleCore
import IsleStorage

/// All presets point to the same stdio helper. Rendering never edits client files.
struct MCPConnection: Sendable {
    static let applicationName = Policy.displayName + ".app"

    private enum Config {
        static let server = "paperisle"
        static let helperDirectory = "Contents/Helpers"
        static let invalid = Problem("无法确定系统应用程序目录，不能生成 MCP 配置。")
        static let transport = "stdio", local = "local"
        static let add = "mcp add", editorAdd = "--add-mcp"
        static let scope = "--scope user", stdio = "--transport " + transport, separator = "--"
        static let toolFlag = "--tools", toolSeparator = ","
        static let tomlSection = "mcp_servers"
        static let jsonOptions: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
    }

    private enum Key {
        static let root = "mcpServers", editor = "servers", zed = "context_servers", openCode = "mcp"
        static let name = "name", command = "command", args = "args", type = "type"
        static let tools = "tools"
        static let env = "env", environment = "environment"
    }

    let helper: URL

    private init(helper: URL) {
        self.helper = helper
    }

    // A configuration can be copied before installation. Only the explicit probe runs the service.
    static func standard() throws -> Self {
        guard let applications = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first else {
            throw Config.invalid
        }
        let helper = applications.appending(path: applicationName, directoryHint: .isDirectory)
            .appending(path: Config.helperDirectory, directoryHint: .isDirectory)
            .appending(path: MCPContract.name, directoryHint: .notDirectory)
        _ = try MCPAccess.direct(helper)
        return Self(helper: helper)
    }

    private static func shell(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func toml(_ value: String) -> String {
        let literal = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(literal)\""
    }

    private static func json(_ value: [String: Any], pretty: Bool) throws -> String {
        let options = pretty ? Config.jsonOptions.union(.prettyPrinted) : Config.jsonOptions
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: options), as: UTF8.self)
    }

    private func definition(_ layout: MCPRecipe.JSONLayout) -> [String: Any] {
        var server: [String: Any]
        if layout == .openCode {
            server = [Key.type: Config.local, Key.command: [helper.path]]
        } else {
            server = [Key.command: helper.path, Key.args: [String]()]
            switch layout {
            case .copilot, .copilotCLI:
                server[Key.type] = layout == .copilot ? Config.transport : Config.local
                server[Key.tools] = MCPContract.tools.sorted()
            case .vscode: server[Key.type] = Config.transport
            default: break
            }
        }
        return server
    }

    private func object(_ layout: MCPRecipe.JSONLayout, token: String? = nil) -> [String: Any] {
        var item = definition(layout)
        if let token {
            item[layout == .openCode ? Key.environment : Key.env] = [MCPAccess.tokenEnvironment: token]
        }
        let root: String
        switch layout {
        case .entry: return item
        case .standard, .copilot, .copilotCLI: root = Key.root
        case .vscode: root = Key.editor
        case .zed: root = Key.zed
        case .openCode: root = Key.openCode
        }
        return [root: [Config.server: item]]
    }

    /// Never embed secrets in a registration command. Terminal profiles
    /// have a matching JSON/TOML recipe for their private settings file.
    func privateConfiguration(_ selection: MCPClientSelection, token: String) throws -> String {
        guard MCPAccess.Key(token) != nil else { throw Config.invalid }
        switch selection.privateRecipe {
        case .json(let layout): return try Self.json(object(layout, token: token), pretty: true)
        case .toml:
            let header = "[\(Config.tomlSection).\(Config.server).\(Key.env)]"
            return try configuration(.toml) + "\n\n" + header + "\n\(MCPAccess.tokenEnvironment) = \(Self.toml(token))"
        case .command, .manual: throw Config.invalid
        }
    }

    private func command(_ cli: MCPRecipe.CLI) throws -> String {
        let path = Self.shell(helper.path)
        let parts: [String]
        switch cli {
        case .vscode:
            var server = definition(.vscode)
            server[Key.name] = Config.server
            parts = [Config.editorAdd, Self.shell(try Self.json(server, pretty: false))]
        case .claude, .gemini:
            let suffix = cli == .claude ? [Config.separator, path] : [path]
            parts = [Config.add, Config.scope, Config.stdio, Config.server] + suffix
        case .codex, .openCode, .copilot:
            let tools = cli == .copilot
                ? [Config.toolFlag, Self.shell(MCPContract.tools.sorted().joined(separator: Config.toolSeparator))]
                : []
            parts = [Config.add, Config.server] + tools + [Config.separator, path]
        }
        return ([cli.rawValue] + parts).joined(separator: " ")
    }

    func configuration(_ recipe: MCPRecipe) throws -> String {
        switch recipe {
        case .command(let cli): return try command(cli)
        case .json(let layout): return try Self.json(object(layout), pretty: true)
        case .toml:
            return "[\(Config.tomlSection).\(Config.server)]\n\(Key.command) = \(Self.toml(helper.path))"
        case .manual:
            return """
            名称    \(Config.server)
            传输    \(Config.transport)
            程序    \(helper.path)
            参数    留空
            环境    留空
            """
        }
    }
}

enum MCPPermission {
    case allow(Shelf, folderIDs: Set<UUID>? = nil, imagePreviews: Bool = MCPAccess.defaultImagePreviews,
               replacing: MCPAccess.Grant? = nil)
    case revoke(UUID), revokeAll

    static let stale = Problem("知识库已变化，刷新后再检查授权。")
    static let busy = Problem("正在处理其他操作，请稍后重试。")
    static let didChange = Notification.Name(Policy.subsystem + ".mcpPermissionDidChange")

    func validate(shelves: [Shelf]) throws {
        if case .allow(let selected, let roots, _, let previous) = self {
            guard selected.mode != .example, previous?.matches(selected.library) != false, shelves.contains(where: {
                $0.id == selected.id && $0.library.revision == selected.library.revision &&
                    $0.library.root == selected.library.root && $0.mode == selected.mode
            }) else { throw Self.stale }
            _ = try MCPAccess.visibleFolders(roots, in: selected.library.folders)
        }
    }

    func apply(to client: MCPAccess.Client?, migrating pending: MCPAccess.Grant?) throws {
        switch self {
        case .allow(let shelf, let roots, let previews, let previous):
            guard let client else { throw Self.stale }
            try MCPAccess.registry().allow(shelf.library, for: client, folderIDs: roots,
                                           imagePreviews: previews, replacing: previous, migrating: pending)
        case .revoke(let id):
            guard let client else { throw Self.stale }
            try MCPAccess.registry().revoke(id: id, for: client)
        case .revokeAll: try MCPAccess.revokeAll()
        }
    }
}

struct MCPInventory {
    let shelves: [Shelf]
    let grants: [MCPAccess.Grant]

    init(shelves: [Shelf], grants: [MCPAccess.Grant]) {
        self.shelves = shelves.filter { $0.mode != .example }
        self.grants = grants
    }

    // A disconnected or replaced mount still needs a visible way to withdraw access.
    var detached: [MCPAccess.Grant] {
        grants.filter { grant in !shelves.contains { grant.matches($0.library) } }
    }

    func grant(for shelf: Shelf) -> MCPAccess.Grant? {
        guard shelf.mode != .example else { return nil }
        return grants.first { $0.matches(shelf.library) }
    }

    func allowed(_ shelf: Shelf) -> Bool {
        guard let grant = grant(for: shelf) else { return false }
        guard let roots = grant.folderIDs else { return true }
        return (try? MCPAccess.visibleFolders(roots, in: shelf.library.folders)) != nil
    }
}

extension Workspace {
    func changePermission(_ action: MCPPermission, for client: MCPAccess.Client?,
                          migrating pending: MCPAccess.Grant? = nil) async throws {
        guard !inProgress, !writingActive else { throw MCPPermission.busy }
        try action.validate(shelves: shelves)
        inProgress = true
        defer { inProgress = false }
        try await Task.detached(priority: .userInitiated) {
            try action.apply(to: client, migrating: pending)
        }.value
        NotificationCenter.default.post(name: MCPPermission.didChange, object: nil)
    }
}
