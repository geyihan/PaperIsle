import Foundation
import IsleCore

/// Profiles describe the client-side configuration only. A preset grants no access.
enum MCPClient: String, CaseIterable, Sendable {
    case generic = "通用 MCP"
    case cursor = "Cursor"
    case vscode = "VS Code"
    case vscodeCopilot = "VS Code · Copilot"
    case zcode = "ZCode"
    case trae = "TRAE"
    case jetbrains = "JetBrains AI Assistant"
    case windsurf = "Windsurf"
    case zed = "Zed"
    case cline = "Cline"
    case kiro = "Kiro"
    case claude = "Claude Code"
    case gemini = "Gemini CLI"
    case openCode = "OpenCode"
    case codex = "Codex"
    case copilot = "GitHub Copilot CLI"
    case qwen = "Qwen Code"
    case desktop = "Claude Desktop"

    enum Section: String, CaseIterable {
        case general = "其他客户端"
        case editor = "IDE 与编辑器"
        case terminal = "命令行"
        case desktop = "桌面客户端"
    }

    struct Profile {
        let section: Section
        let location: String
        let primary: MCPRecipe
        let alternatives: [MCPRecipe]
        var formats: [MCPRecipe] { [primary] + alternatives }

        init(_ section: Section, _ location: String, _ primary: MCPRecipe = .json(.standard),
             _ alternatives: MCPRecipe...) {
            self.section = section
            self.location = location
            self.primary = primary
            self.alternatives = alternatives
        }
    }

    private enum Location {
        static let copilot = "$COPILOT_HOME/mcp-config.json（默认 ~/.copilot/mcp-config.json）"
    }

    private enum Search {
        static let terminal = "cli"
        static let general: Set<String> = ["stdio", "json", "通用", "手动"]
        static func key(_ value: String) -> String {
            value.lowercased().filter { !$0.isWhitespace }
        }
    }

    static func matching(_ query: String) -> [MCPClient] {
        let key = Search.key(String(query.prefix(Policy.maxQuery)))
        if key.isEmpty { return allCases }
        return allCases.filter { client in
            let section = client.profile.section
            if key == Search.terminal { return section == .terminal || client == .kiro || client == .cline }
            if client == .generic, Search.general.contains(key) { return true }
            return Search.key(client.rawValue).contains(key) || Search.key(section.rawValue).contains(key)
        }
    }

    var profile: Profile {
        switch self {
        case .generic:
            return Profile(.general, "适用于使用 mcpServers 的本机客户端。只接受单个服务时选「服务项」。",
                           .json(.standard), .json(.entry), .manual)
        case .cursor: return Profile(.editor, "~/.cursor/mcp.json")
        case .vscode:
            return Profile(.editor, "专属配置只放用户级 mcp.json。.vscode/mcp.json 只放无凭据模板。",
                           .json(.vscode), .command(.vscode))
        case .vscodeCopilot: return Profile(.editor, Location.copilot, .json(.copilot))
        case .zcode: return Profile(.editor, "设置 → MCP 服务器 → 新建 MCP 服务器 → JSON → 完整配置")
        case .trae: return Profile(.editor, "MCP Server → 原始配置（JSON）→ mcp.json")
        case .jetbrains: return Profile(.editor, "设置 → Tools → AI Assistant → Model Context Protocol → 添加")
        case .windsurf: return Profile(.editor, "在 MCP 设置中打开 mcp_config.json")
        case .zed: return Profile(.editor, "在 Zed 的 settings.json 中合并 context_servers", .json(.zed))
        case .cline: return Profile(.editor, "打开 Cline 的 MCP 设置 JSON。CLI 使用 ~/.cline/data/settings/cline_mcp_settings.json")
        case .kiro: return Profile(.editor, "Kiro IDE 与 Kiro CLI 共用 ~/.kiro/settings/mcp.json")
        case .claude:
            return Profile(.terminal, "项目 .mcp.json 只放无凭据模板。专属配置仅用于个人设置。",
                           .command(.claude), .json(.standard))
        case .gemini:
            return Profile(.terminal, "~/.gemini/settings.json", .command(.gemini), .json(.standard))
        case .openCode:
            return Profile(.terminal, "在 opencode.json 的 mcp 下合并配置", .json(.openCode), .command(.openCode))
        case .codex:
            return Profile(.terminal, "$CODEX_HOME/config.toml（默认 ~/.codex/config.toml）",
                           .command(.codex), .toml)
        case .copilot:
            return Profile(.terminal, Location.copilot, .command(.copilot), .json(.copilotCLI))
        case .qwen: return Profile(.terminal, "~/.qwen/settings.json")
        case .desktop: return Profile(.desktop, "Claude Desktop → 设置 → 开发者 → 编辑配置")
        }
    }
}

enum MCPRecipe: Hashable, Sendable {
    enum JSONLayout: CaseIterable {
        case standard, entry, vscode, copilot, copilotCLI, zed, openCode
    }
    enum CLI: String, CaseIterable {
        case vscode = "code", claude, gemini, openCode = "opencode", codex, copilot
    }
    case command(CLI), json(JSONLayout), toml, manual

    var label: String {
        switch self {
        case .command: return "终端命令"
        case .json(.entry): return "服务项"
        case .json: return "JSON"
        case .toml: return "TOML"
        case .manual: return "手动填写"
        }
    }

    var button: String {
        switch self {
        case .command: return "复制命令"
        case .manual: return "复制参数"
        default: return "复制配置"
        }
    }

    func guidance(for client: MCPClient) -> String {
        switch self {
        case .command(.vscode): return "在终端运行，写入 VS Code 编辑器管理的用户配置。需要 code 命令。"
        case .command(.openCode): return "在终端运行。安装位置由当前 OpenCode 版本决定，也可直接使用 JSON。"
        case .command: return "在终端运行一次，注册到 \(client.rawValue) 的用户配置。"
        case .manual: return "选择本地 stdio 传输，分别填写名称和程序路径。参数留空。"
        case .json(.entry): return "仅复制服务参数，适用于由客户端单独指定服务名的界面。"
        default: return client.profile.location
        }
    }
}

struct MCPClientSelection: Hashable {
    let client: MCPClient
    let recipe: MCPRecipe

    var privateRecipe: MCPRecipe {
        switch recipe {
        case .json, .toml: return recipe
        case .command, .manual:
            return client.profile.formats.first {
                switch $0 {
                case .json, .toml: return true
                case .command, .manual: return false
                }
            } ?? .json(.standard)
        }
    }

    init(_ client: MCPClient = .generic, preferred: MCPRecipe? = nil) {
        self.client = client
        let profile = client.profile
        if let preferred, profile.formats.contains(preferred) {
            recipe = preferred
        } else {
            recipe = profile.primary
        }
    }
}
