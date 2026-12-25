import AppKit
import Testing
import IsleCore
@testable import IsleStorage
@testable import PaperIsle

@Suite("MCP 客户端专属配置")
struct MCPPrivateConfigurationTests {
    private typealias Object = [String: Any]
    private enum Sample {
        // Synthetic values only. No real registry, system clipboard or client configuration.
        static let token = String(repeating: "a7", count: MCPAccess.ClientPolicy.tokenBytes)
        static let other = String(repeating: "b9", count: MCPAccess.ClientPolicy.tokenBytes)
        static let server = "paperisle", env = "env", environment = "environment"
        static let command = "command", args = "args"
        static let tomlEnv = "[mcp_servers.paperisle.env]"
        static let invalid = ["", String(token.dropLast()), token + "0", token.uppercased(),
                              token + "\n", " " + token, "!" + String(token.dropFirst())]
    }

    private func server(_ text: String, layout: MCPRecipe.JSONLayout) throws -> Object {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        let root: String
        switch layout {
        case .entry: return object
        case .standard, .copilot, .copilotCLI: root = "mcpServers"
        case .vscode: root = "servers"
        case .zed: root = "context_servers"
        case .openCode: root = "mcp"
        }
        #expect(Array(object.keys) == [root])
        let group = try #require(object[root] as? Object)
        #expect(Array(group.keys) == [Sample.server])
        return try #require(group[Sample.server] as? Object)
    }

    @Test("所有预设只在本服务环境中加入凭据，保留原程序、空参数和工具清单")
    func environmentOnly() throws {
        let connection = try MCPConnection.standard()
        for client in MCPClient.allCases {
            for recipe in client.profile.formats {
                let choice = MCPClientSelection(client, preferred: recipe)
                let text = try connection.privateConfiguration(choice, token: Sample.token)
                let plain = try connection.configuration(choice.privateRecipe)
                #expect(text.components(separatedBy: Sample.token).count == 2)
                switch choice.privateRecipe {
                case .command, .manual:
                    Issue.record("专属配置必须回退到客户端配置文件格式")
                case .toml:
                    let suffix = "\n\n\(Sample.tomlEnv)\n\(MCPAccess.tokenEnvironment) = \"\(Sample.token)\""
                    #expect(text == plain + suffix)
                    #expect(!plain.contains(Sample.token))
                case .json(let layout):
                    var item = try server(text, layout: layout)
                    let key = layout == .openCode ? Sample.environment : Sample.env
                    let environment = try #require(item.removeValue(forKey: key) as? [String: String])
                    #expect(environment == [MCPAccess.tokenEnvironment: Sample.token])
                    if layout == .openCode {
                        #expect(item[Sample.command] as? [String] == [connection.helper.path])
                        #expect(item[Sample.args] == nil)
                    } else {
                        #expect(item[Sample.command] as? String == connection.helper.path)
                        #expect(item[Sample.args] as? [String] == [])
                    }
                    let original = try server(plain, layout: layout)
                    #expect(NSDictionary(dictionary: item).isEqual(to: original))
                }
            }
        }
    }

    @Test("命令和手填回退到对应的文件配置，显式服务项保持无外层包装")
    func fallback() {
        let cases: [(MCPClient, MCPRecipe, MCPRecipe)] = [
            (.vscode, .command(.vscode), .json(.vscode)),
            (.claude, .command(.claude), .json(.standard)),
            (.gemini, .command(.gemini), .json(.standard)),
            (.openCode, .command(.openCode), .json(.openCode)),
            (.codex, .command(.codex), .toml),
            (.copilot, .command(.copilot), .json(.copilotCLI)),
            (.generic, .manual, .json(.standard)),
            (.generic, .json(.entry), .json(.entry)),
            (.vscodeCopilot, .json(.copilot), .json(.copilot))
        ]
        for (client, recipe, expected) in cases {
            let choice = MCPClientSelection(client, preferred: recipe)
            #expect(choice.recipe == recipe)
            #expect(choice.privateRecipe == expected)
        }
        #expect(MCPClientSelection(.codex, preferred: .manual).privateRecipe == .toml)
    }

    @Test("连续生成两份专属配置不串用凭据，公开预设和命令始终无密")
    func publicConfigurationRemainsCredentialFree() throws {
        let connection = try MCPConnection.standard()
        for client in MCPClient.allCases {
            for recipe in client.profile.formats {
                let choice = MCPClientSelection(client, preferred: recipe)
                let initial = try connection.configuration(recipe)
                _ = try connection.privateConfiguration(choice, token: Sample.token)
                let updated = try connection.privateConfiguration(choice, token: Sample.other)
                #expect(!updated.contains(Sample.token))
                #expect(updated.contains(Sample.other))
                let publicText = try connection.configuration(recipe)
                #expect(publicText == initial)
                #expect(!publicText.contains(MCPAccess.tokenEnvironment))
                #expect(!publicText.contains(Sample.token))
                #expect(!publicText.contains(Sample.other))
            }
        }
    }

    @Test("非法凭据在生成任何配置前被拒绝")
    func invalidToken() throws {
        let connection = try MCPConnection.standard()
        for client in MCPClient.allCases {
            for invalid in Sample.invalid {
                #expect(throws: Problem.self) {
                    try connection.privateConfiguration(MCPClientSelection(client), token: invalid)
                }
            }
        }
    }

    @Test("剪贴板仅清除本次专属配置，保留用户后续复制的内容")
    @MainActor func privateClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = MCPPrivateClipboard(board: board)
        try clipboard.copy(Sample.token)
        #expect(board.string(forType: .string) == Sample.token)
        #expect(board.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
        clipboard.clear()
        #expect(board.string(forType: .string) == nil)
        try clipboard.copy(Sample.token)
        board.clearContents()
        board.setString(Sample.other, forType: .string)
        clipboard.clear()
        #expect(board.string(forType: .string) == Sample.other)
    }
}
