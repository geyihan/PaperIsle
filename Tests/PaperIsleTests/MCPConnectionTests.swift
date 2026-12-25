import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("MCP 连接与授权面板")
struct MCPConnectionTests {
    private enum Sample {
        static let library = "交付手册"
        static let folder = #"纸屿 ' " \ $HOME $(echo hello)"#
        static let relative = "../Library"
        static let ownerExecutable = 0o700, ownerReadWrite = 0o600
        static let renamed = "other-helper"
        static let manifest = "Config/Info.plist"
    }

    private func fixture(_ action: (URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString).appending(path: Sample.folder)
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root.deletingLastPathComponent()) }
        let helper = root.appending(path: MCPContract.name)
        try Data().write(to: helper)
        try fs.setAttributes([.posixPermissions: Sample.ownerExecutable], ofItemAtPath: helper.path)
        try action(helper, root)
    }

    private struct PackageInfo: Decodable {
        let application: String
        let service: String

        private enum CodingKeys: String, CodingKey {
            case application = "CFBundleName"
            case service = "PaperIsleMCPExecutable"
        }
    }

    @Test("系统应用目录的目标与打包脚本使用的应用名和服务名一致")
    func standardLocation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: Sample.manifest))
        let info = try PropertyListDecoder().decode(PackageInfo.self, from: data)
        #expect(info.application == Policy.displayName)
        #expect(info.service == MCPContract.name)
        let config = try MCPConnection.standard()
        let expected = try Expected.program()
        #expect(config.helper.path == expected.path)
        #expect(try MCPAccess.direct(config.helper) == expected.path)
    }

    @Test("程序探针复查可执行权限、缺失、名称、同名目录和链接")
    func invalid() throws {
        try fixture { helper, root in
            let fs = FileManager.default
            #expect(MCPProbe.isExecutable(helper))
            try fs.setAttributes([.posixPermissions: Sample.ownerReadWrite], ofItemAtPath: helper.path)
            #expect(!MCPProbe.isExecutable(helper))
            try fs.setAttributes([.posixPermissions: Sample.ownerExecutable], ofItemAtPath: helper.path)
            let renamed = root.appending(path: Sample.renamed)
            try fs.moveItem(at: helper, to: renamed)
            #expect(!MCPProbe.isExecutable(helper))
            #expect(!MCPProbe.isExecutable(renamed))
            try fs.createSymbolicLink(at: helper, withDestinationURL: renamed)
            #expect(!MCPProbe.isExecutable(helper))
            try fs.removeItem(at: helper)
            try fs.createDirectory(at: helper, withIntermediateDirectories: false)
            #expect(!MCPProbe.isExecutable(helper))
        }
    }

    @Test("服务端仍拒绝相对路径、根目录、控制符和空的自定义数据目录")
    func invalidHome() throws {
        try fixture { _, root in
            for bad in [Sample.relative, "/", root.path + "\n", ""] {
                #expect(throws: Problem.self) { try MCPAccess.home(override: bad) }
            }
        }
    }

    @Test("同路径异库、未连接授权、示例库和过期预览")
    func visibility() throws {
        try fixture { _, root in
            let id = UUID()
            func shelf(_ mode: AccessMode, id: UUID, revision: UUID = UUID()) -> Shelf {
                Shelf(library: Library(id: id, name: Sample.library, revision: revision,
                                       root: root, documents: []), mode: mode)
            }
            let grantData = try JSONEncoder().encode(["id": id.uuidString, "path": root.path])
            let grant = try JSONDecoder().decode(MCPAccess.Grant.self, from: grantData)
            let owner = shelf(.readOnly, id: id)
            let sample = shelf(.example, id: UUID())
            let other = shelf(.editor, id: UUID())
            let list = MCPInventory(shelves: [owner, sample], grants: [grant])
            #expect(list.shelves.count == 1)
            #expect(list.allowed(owner) && !list.allowed(other))
            #expect(list.detached.isEmpty)
            #expect(MCPInventory(shelves: [other], grants: [grant]).detached == [grant])
            try MCPPermission.allow(owner).validate(shelves: list.shelves)
            try MCPPermission.revoke(id).validate(shelves: [])
            #expect(throws: Problem.self) { try MCPPermission.allow(sample).validate(shelves: [sample]) }
            #expect(throws: Problem.self) { try MCPPermission.allow(owner).validate(shelves: [shelf(.readOnly, id: id)]) }
            #expect(throws: Problem.self) { try MCPPermission.allow(owner).validate(shelves: [other]) }
        }
    }

    @Test("所有客户端只提供标准安装路径，不带个人环境，多次生成一致")
    func recipes() throws {
        let config = try MCPConnection.standard()
        let second = try MCPConnection.standard()
        let path = try Expected.program().path
        let formats = Set(MCPClient.allCases.flatMap { $0.profile.formats })
        for cli in MCPRecipe.CLI.allCases { #expect(formats.contains(.command(cli))) }
        for json in MCPRecipe.JSONLayout.allCases { #expect(formats.contains(.json(json))) }
        #expect(formats.contains(.manual))
        #expect(formats.contains(.toml))
        for client in MCPClient.allCases {
            let choices = client.profile.formats
            #expect(Set(choices.map(\.label)).count == choices.count)
            #expect(MCPClientSelection(client).recipe == choices.first)
            for option in choices {
                let text = try config.configuration(option)
                #expect(text.contains(path))
                #expect(!text.contains(Policy.homeOverride))
                #expect(!text.contains(Policy.customCLIKey))
                #expect(text == (try second.configuration(option)))
                #expect(!option.guidance(for: client).isEmpty)
                #expect(!option.button.isEmpty)
                #expect(MCPClientSelection(client, preferred: option).recipe == option)
            }
        }
    }

    @Test("搜索别名、空结果和切换客户端回退，避免沿用上个客户端的命令")
    func switching() {
        #expect(MCPClient.matching("  ") == MCPClient.allCases)
        #expect(MCPClient.matching("vsCode") == [.vscode, .vscodeCopilot])
        #expect(MCPClient.matching("stdio") == [.generic])
        #expect(MCPClient.matching("IDE").contains(.cursor))
        #expect(MCPClient.matching("CLI").contains(.claude))
        #expect(MCPClient.matching("CLI").contains(.kiro))
        #expect(!MCPClient.matching("CLI").contains(.desktop))
        #expect(MCPClient.matching("unknown client").isEmpty)
        #expect(MCPClientSelection().client == .generic)
        #expect(MCPClientSelection(.cursor, preferred: .toml).recipe == .json(.standard))
        #expect(MCPClientSelection(.gemini, preferred: .command(.claude)).recipe == .command(.gemini))
    }

    private enum Expected {
        typealias Object = [String: Any]
        static let appExtension = "app"
        static let helpers = "Contents/Helpers"
        static let server = "paperisle"
        static let transport = "stdio", local = "local"
        static let command = "command", arguments = "args", type = "type", tools = "tools"
        static let standard = "mcpServers", vscode = "servers", zed = "context_servers", openCode = "mcp"
        static let editorPrefix = "code --add-mcp '"
        static let add = "mcp add"
        static let scope = "--scope user --transport \(transport)"
        static let empty = "留空"
        static let name = "name", separator = "--", toolFlag = "--tools"
        static let section = "mcp_servers"
        static let manualName = "名称", manualTransport = "传输", manualProgram = "程序"
        static let manualArguments = "参数", manualEnvironment = "环境"

        static func program() throws -> URL {
            let applications = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)
            let directory = try #require(applications.first)
            return directory.appending(path: Policy.displayName, directoryHint: .notDirectory)
                .appendingPathExtension(appExtension)
                .appending(path: helpers, directoryHint: .isDirectory)
                .appending(path: MCPContract.name, directoryHint: .notDirectory)
        }

        static func definition(_ layout: MCPRecipe.JSONLayout, path: String) -> Object {
            var entry: Object = [command: path, arguments: [String]()]
            let wrapper: String
            switch layout {
            case .entry: return entry
            case .standard: wrapper = standard
            case .vscode:
                wrapper = vscode
                entry[type] = transport
            case .copilot, .copilotCLI:
                wrapper = standard
                entry[type] = layout == .copilot ? transport : local
                entry[tools] = MCPContract.tools.sorted()
            case .zed: wrapper = zed
            case .openCode:
                wrapper = openCode
                entry = [type: local, command: [path]]
            }
            return [wrapper: [server: entry]]
        }

        static func validateJSON(_ text: String, expected: Object) throws {
            let decoded = try JSONSerialization.jsonObject(with: Data(text.utf8))
            let object = try #require(decoded as? NSDictionary)
            #expect(object.isEqual(to: expected))
        }
    }

    @Test("七种 JSON 的封装、服务名、类型、空参数与工具名单匹配，无环境字段")
    func jsonLayouts() throws {
        let config = try MCPConnection.standard()
        let path = try Expected.program().path
        for layout in MCPRecipe.JSONLayout.allCases {
            let text = try config.configuration(.json(layout))
            try Expected.validateJSON(text, expected: Expected.definition(layout, path: path))
        }
    }

    @Test("终端只调用客户端短名，核对引号、参数顺序、分隔符和编辑器的单一 JSON 参数")
    func cliArguments() throws {
        let config = try MCPConnection.standard()
        let path = try Expected.program().path
        for cli in MCPRecipe.CLI.allCases {
            let line = try config.configuration(.command(cli))
            let prefix = "\(cli.rawValue) \(Expected.add)"
            switch cli {
            case .vscode:
                try #require(line.hasPrefix(Expected.editorPrefix) && line.hasSuffix("'"))
                let payload = String(line.dropFirst(Expected.editorPrefix.count).dropLast())
                try Expected.validateJSON(payload, expected: [
                    Expected.name: Expected.server, Expected.type: Expected.transport,
                    Expected.command: path, Expected.arguments: [String]()
                ])
            case .claude, .gemini:
                let separator = cli == .claude ? Expected.separator + " " : ""
                #expect(line == "\(prefix) \(Expected.scope) \(Expected.server) \(separator)'\(path)'")
            case .copilot:
                let tools = MCPContract.tools.sorted().joined(separator: ",")
                let head = "\(prefix) \(Expected.server) \(Expected.toolFlag) '\(tools)'"
                #expect(line == "\(head) \(Expected.separator) '\(path)'")
            case .codex, .openCode:
                #expect(line == "\(prefix) \(Expected.server) \(Expected.separator) '\(path)'")
            }
        }
    }

    @Test("Codex TOML 仅包含服务段与标准程序，路径字符串可以往返")
    func codexTOML() throws {
        let config = try MCPConnection.standard()
        let text = try config.configuration(.toml)
        let path = try Expected.program().path
        let section = "[\(Expected.section).\(Expected.server)]"
        let assignment = "\(Expected.command) = "
        #expect(text == "\(section)\n\(assignment)\"\(path)\"")
        let value = text.dropFirst(section.count + 1 + assignment.count)
        let decoded = try JSONDecoder().decode(String.self, from: Data(value.utf8))
        #expect(decoded == config.helper.path)
    }

    @Test("手动填写的名称、传输和程序与 JSON 一致，参数和环境均留空")
    func manual() throws {
        let config = try MCPConnection.standard()
        let manual = try config.configuration(.manual)
        let fields = manual.split(whereSeparator: \.isWhitespace).map(String.init)
        let path = try Expected.program().path
        #expect(fields == [Expected.manualName, Expected.server, Expected.manualTransport, Expected.transport,
                           Expected.manualProgram, path, Expected.manualArguments, Expected.empty,
                           Expected.manualEnvironment, Expected.empty])
    }
}
