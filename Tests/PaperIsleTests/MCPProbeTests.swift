import Darwin
import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("应用内 MCP 服务检测")
struct MCPProbeTests {
    private typealias JSON = [String: Any]
    private enum Fixture {
        static let discover = "server/discover", list = "tools/list"
        static let initialize = "initialize", initialized = "notifications/initialized"
        static let protocolVersion = "2025-11-25"
        static let executable = 0o700
        static let newline = UInt8(ascii: "\n")
        static let timeout: Duration = .seconds(1)
        static let pidFile = "probe.pid"
        static let exitFailure = "exit 2"
    }

    private func line(_ method: String, _ fields: JSON, modern: Bool = true) throws -> Data {
        let server = ["name": MCPContract.name, "version": MCPContract.version]
        var result: JSON = modern ? [
            "resultType": "complete", "cacheScope": MCPContract.catalogScope,
            "ttlMs": MCPContract.catalogTTLMilliseconds, "_meta": [MCPContract.serverKey: server]
        ] : [:]
        result.merge(fields) { _, new in new }
        let message: JSON = ["id": method, "jsonrpc": MCPContract.rpc, "result": result]
        var bytes = try JSONSerialization.data(withJSONObject: message)
        bytes.append(Fixture.newline)
        return bytes
    }

    private func catalog(_ listing: JSON, hint: Any = true) -> JSON {
        let tools = MCPContract.tools.map { name -> JSON in
            ["name": name, "annotations": ["readOnlyHint": hint], "inputSchema": ["type": "object"]]
        }
        var catalog: JSON = ["tools": tools]
        catalog.merge(listing) { _, new in new }
        return catalog
    }

    private func replies(discovery: JSON = [:], listing: JSON = [:], hint: Any = true) throws -> Data {
        var intro: JSON = ["supportedVersions": [MCPContract.modern], "capabilities": ["tools": JSON()]]
        intro.merge(discovery) { _, new in new }
        return try line(Fixture.discover, intro) + line(Fixture.list, catalog(listing, hint: hint))
    }

    private func handshake(_ fields: JSON = [:]) throws -> Data {
        var hello: JSON = ["protocolVersion": Fixture.protocolVersion, "capabilities": ["tools": JSON()],
                           "serverInfo": ["name": MCPContract.name, "version": MCPContract.version]]
        hello.merge(fields) { _, new in new }
        return try line(Fixture.initialize, hello, modern: false)
    }

    private func legacyCatalog(_ fields: JSON = [:], hint: Any = true) throws -> Data {
        try line(Fixture.list, catalog(fields, hint: hint), modern: false)
    }

    // The legacy helper withholds its catalog until the client acknowledges initialization.
    private func server(earlyClose: Bool = false, failAfterListing: Bool = false) throws -> String {
        let modern = String(decoding: try replies(), as: UTF8.self)
        let greeting = String(decoding: try handshake(), as: UTF8.self)
        let tools = String(decoding: try legacyCatalog(), as: UTF8.self)
        return """
        test -z "$\(Policy.homeOverride)"
        read -r first
        case "$first" in
          *\(Fixture.discover)*)
            read -r listing
            if read -r more; then \(Fixture.exitFailure); fi
            printf '%s' '\(modern)' ;;
          *\(Fixture.initialize)*)
            \(earlyClose ? "exec 0<&-" : "")
            printf '%s' '\(greeting)'
            read -r ack
            case "$ack" in *\(Fixture.initialized)*) ;; *) \(Fixture.exitFailure) ;; esac
            read -r listing
            case "$listing" in *\(Fixture.list)*) ;; *) \(Fixture.exitFailure) ;; esac
            if read -r more; then \(Fixture.exitFailure); fi
            printf '%s' '\(tools)'
            \(failAfterListing ? Fixture.exitFailure : ":") ;;
          *) \(Fixture.exitFailure) ;;
        esac
        """
    }

    private func fixture(_ script: String, verify: (URL) throws -> Void) throws {
        let fs = FileManager.default
        let parent = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: parent) }
        let helper = parent.appending(path: MCPContract.name, directoryHint: .notDirectory)
        try Data(("#!/bin/sh\nset -eu\n" + script).utf8).write(to: helper, options: .withoutOverwriting)
        try fs.setAttributes([.posixPermissions: Fixture.executable], ofItemAtPath: helper.path)
        try verify(helper)
    }

    @Test("逐请求版本声明只探测服务和工具，不携带授权或文档参数")
    func discoveryOnly() throws {
        let requests = try MCPProbe.requests().split(separator: Fixture.newline)
        let methods = [Fixture.discover, Fixture.list]
        try #require(requests.count == methods.count)
        for (data, method) in zip(requests, methods) {
            let request = try #require(try JSONSerialization.jsonObject(with: data) as? JSON)
            #expect(Set(request.keys) == ["id", "jsonrpc", "method", "params"])
            #expect(request["method"] as? String == method && request["id"] as? String == method)
            let parameters = try #require(request["params"] as? JSON)
            #expect(Set(parameters.keys) == ["_meta"])
            let meta = try #require(parameters["_meta"] as? JSON)
            #expect(Set(meta.keys) == [MCPContract.versionKey, MCPContract.capabilitiesKey])
            #expect(meta[MCPContract.versionKey] as? String == MCPContract.modern)
            #expect((meta[MCPContract.capabilitiesKey] as? JSON)?.isEmpty == true)
        }
    }

    @Test("旧版首条请求仅声明版本和客户端，确认通知无 ID，工具列表不带新版字段")
    func legacyRequests() throws {
        let first = try MCPProbe.initializeRequest().split(separator: Fixture.newline)
        let remaining = try MCPProbe.initializedRequests().split(separator: Fixture.newline)
        try #require(first.count == 1 && remaining.count == 2)
        let intro = try #require(try JSONSerialization.jsonObject(with: first[0]) as? JSON)
        #expect(intro["method"] as? String == Fixture.initialize)
        #expect(intro["id"] as? String == Fixture.initialize)
        let params = try #require(intro["params"] as? JSON)
        #expect(Set(params.keys) == ["protocolVersion", "clientInfo", "capabilities"])
        #expect(params["protocolVersion"] as? String == Fixture.protocolVersion)
        #expect((params["capabilities"] as? JSON)?.isEmpty == true)
        let client = try #require(params["clientInfo"] as? [String: String])
        #expect(Set(client.keys) == ["name", "version"])
        let ack = try #require(try JSONSerialization.jsonObject(with: remaining[0]) as? JSON)
        #expect(Set(ack.keys) == ["jsonrpc", "method"])
        #expect(ack["method"] as? String == Fixture.initialized)
        let list = try #require(try JSONSerialization.jsonObject(with: remaining[1]) as? JSON)
        #expect(Set(list.keys) == ["jsonrpc", "method", "id"])
        #expect(list["method"] as? String == Fixture.list)
    }

    @Test("要求私有、无缓存的完整只读工具清单，拒绝错误协议及伪造布尔值")
    func contract() throws {
        let valid = try replies()
        #expect(try MCPProbe.validate(valid) == MCPContract.tools.count)
        let duplicate: JSON = ["name": "list_libraries", "annotations": ["readOnlyHint": true]]
        for bad in try [
            replies(discovery: ["supportedVersions": ["unknown"]]), replies(discovery: ["_meta": JSON()]),
            replies(discovery: ["cacheScope": "public"]), replies(listing: ["ttlMs": 1]),
            replies(listing: ["ttlMs": false]), replies(listing: ["nextCursor": "partial"]),
            replies(listing: ["tools": [JSON]()]),
            replies(listing: ["tools": Array(repeating: duplicate, count: MCPContract.tools.count)]),
            replies(hint: false), replies(hint: 1),
            Data(), Data("invalid\n".utf8), valid.dropLast(), valid + valid,
            valid + Data([.max, Fixture.newline])
        ] {
            #expect(throws: Problem.self) { try MCPProbe.validate(bad) }
        }
    }

    @Test("两轮独立进程按 EOF 正常结束，非零退出与无效路径均失败")
    func subprocess() throws {
        try fixture(server()) { url in
            let count = try MCPProbe.verify(helper: url)
            #expect(count == MCPContract.tools.count)
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url.deletingLastPathComponent()) }
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url, timeout: .zero) }
        }
        try fixture(server(failAfterListing: true)) { url in
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url) }
        }
    }

    @Test("核验旧版握手、身份及完整只读工具清单，拒绝提前返回清单")
    func legacyValidation() throws {
        for bad in try [
            handshake(["protocolVersion": MCPContract.modern]), handshake(["capabilities": JSON()]),
            handshake(["serverInfo": ["name": "other", "version": MCPContract.version]]),
            handshake(["serverInfo": ["name": MCPContract.name, "version": "1.1.0"]]),
            legacyCatalog(), handshake() + legacyCatalog(), handshake().dropLast()
        ] {
            #expect(throws: Problem.self) { try MCPProbe.validateHandshake(bad) }
        }
        for bad in try [
            legacyCatalog(["tools": [JSON]()]), legacyCatalog(["nextCursor": "more"]),
            legacyCatalog(hint: false), legacyCatalog(hint: 1), legacyCatalog() + legacyCatalog()
        ] {
            #expect(throws: Problem.self) { try MCPProbe.validateLegacyCatalog(bad) }
        }
    }

    @Test("新版成功后旧版提前关闭输入，断管不影响主进程")
    func earlyClose() throws {
        try fixture(server(earlyClose: true)) { url in
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url) }
        }
    }

    @Test("已取消的检测不会启动进程")
    func cancellation() async throws {
        try await Task.detached {
            try fixture("echo $$ > \(Fixture.pidFile)") { url in
                withUnsafeCurrentTask { $0?.cancel() }
                #expect(throws: Problem.self) { try MCPProbe.verify(helper: url) }
                #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
                    .appending(path: Fixture.pidFile).path))
            }
        }.value
    }

    @Test("过量输出与不读输入的进程会被停止，超时后不留子进程")
    func bounded() throws {
        try fixture("while :; do printf '%4096s' X; done") { url in
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url) }
        }
        try fixture("trap '' TERM\necho $$ > \(Fixture.pidFile)\nwhile :; do :; done") { url in
            #expect(throws: Problem.self) { try MCPProbe.verify(helper: url, timeout: Fixture.timeout) }
            let pidFile = url.deletingLastPathComponent().appending(path: Fixture.pidFile)
            let pid = try #require(try pid_t(String(contentsOf: pidFile, encoding: .utf8).clean))
            try #require(pid > 1)
            let gone = kill(pid, 0) != 0 && errno == ESRCH
            #expect(gone)
        }
    }
}
