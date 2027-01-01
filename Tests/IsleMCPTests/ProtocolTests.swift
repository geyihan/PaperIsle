import Foundation
import Testing
@testable import IsleMCP

@Suite("MCP 消息与会话", .timeLimit(.minutes(1)))
struct ProtocolTests {
    private typealias Config = ProtocolConfig

    private enum Wire {
        static let list = "tools/list", call = "tools/call", ping = "ping"
        static let ready = "notifications/initialized", cancel = "notifications/cancelled"
        static let discover = "server/discover", initialize = "initialize"
        static let unsupported = "1900-01-01", ticket = "test-id"
        static let composed = "\u{E9}", decomposed = "e\u{301}"
        // Assert the client-facing contract independently of the implementation defaults.
        static let ttlMilliseconds = 0, cacheScope = "private"
        static var modern: Object { [Config.versionKey: Config.modern, Config.capabilitiesKey: Object()] }

        static func handshake(version: String) -> Object {
            ["protocolVersion": version, "capabilities": Object(),
             "clientInfo": ["name": "test-client", "version": "test-version"]]
        }

        static func code(_ reply: Object?) -> RPCError? {
            guard let code = (reply?["error"] as? Object)?["code"] as? Int else { return nil }
            return RPCError(rawValue: code)
        }
    }

    /// No real tools or local registry participate in these tests.
    private struct Peer {
        var session = Session()
        var calls = Calls { _, _ in Issue.record("Unexpected tool invocation") }

        mutating func send(_ method: String, _ params: Object = [:], id: Any? = Wire.ticket) throws -> Object? {
            var input: Object = ["jsonrpc": Config.rpc, "method": method, "params": params]
            input["id"] = id
            return session.handle(try JSONSerialization.data(withJSONObject: input), calls: calls)
        }
    }

    @Test("按字节限长，整行丢弃后从下一帧恢复")
    func framing() {
        var buffer = LineBuffer()
        let exact = Data("{}".utf8) + Data(repeating: UInt8(ascii: " "), count: Config.lineBytes - 2)
        let excess = exact + Data(" {}".utf8)
        let final = Data("[]".utf8)
        var lengths = [Int?]()
        for data in [exact, excess, final] {
            for byte in data { buffer.append(byte) { lengths.append($0?.count) } }
            buffer.append(LineBuffer.delimiter) { lengths.append($0?.count) }
        }
        #expect(lengths == [Config.lineBytes, nil, final.count])
        #expect(Session.accepts(exact))
        #expect(!Session.accepts(excess))
    }

    @Test("限制容器嵌套，忽略引号内的括号和转义字符，解析异常后会话可用")
    func nesting() throws {
        let quoted = try JSONEncoder().encode(String(repeating: #""\[{"#, count: Config.maxDepth))
        func nested(_ count: Int) -> Data {
            Data(repeating: UInt8(ascii: "["), count: count) + quoted +
                Data(repeating: UInt8(ascii: "]"), count: count)
        }
        #expect(Session.accepts(nested(Config.maxDepth)))
        var peer = Peer()
        for bad in [nested(Config.maxDepth + 1), Data(), Data([0xff]), Data("}{".utf8),
                    Data("{]".utf8), Data("\"未结束".utf8)] {
            let reply = peer.session.handle(bad, calls: peer.calls)
            #expect(Wire.code(reply) == .parse)
        }
        let reply = try peer.send(Wire.ping)
        #expect(reply?["id"] as? String == Wire.ticket)
        #expect(reply?["result"] is Object)
    }

    @Test("请求标识符严格区分整数、字符串、布尔值和小数")
    func identifiers() throws {
        let limited = String(repeating: "x", count: Config.identifierBytes)
        #expect(RequestID(limited) == .text(limited))
        #expect(RequestID(limited + "甲") == nil)
        #expect(RequestID("1") != RequestID(1))
        #expect(RequestID(Wire.composed) != RequestID(Wire.decomposed))
        let escaped = try JSONSerialization.jsonObject(with: Data(#""\u00e9""#.utf8), options: .fragmentsAllowed)
        #expect(RequestID(escaped) == RequestID(Wire.composed))
        #expect(RequestID(Int.min) == .number(Int.min))
        #expect(RequestID(Int.max) == .number(Int.max))
        #expect(RequestID(nil) == nil)
        var peer = Peer()
        let rejected = try peer.send(Wire.list, id: Wire.decomposed)
        #expect(Wire.code(rejected) == .request)
        let echoed = try #require(rejected?["id"] as? String)
        #expect(echoed.utf8.elementsEqual(Wire.decomposed.utf8))
        for token in ["1.0", "-2.5", "1e0", "true", "false", "null", "18446744073709551616", "[]"] {
            let json = Data(token.utf8)
            let input = try JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed)
            #expect(integer(input) == nil)
            #expect(RequestID(input) == nil)
        }
    }

    @Test("握手前拒绝工具，未知版本协商回退，收到初始化通知后才可列出工具")
    func handshake() throws {
        var peer = Peer()
        let premature = try peer.send(Wire.ready, id: nil)
        #expect(premature == nil)
        for method in [Wire.list, Wire.call] {
            let reply = try peer.send(method)
            #expect(Wire.code(reply) == .request)
        }
        let invalid = try peer.send(Wire.initialize, Wire.handshake(version: " "))
        #expect(Wire.code(invalid) == .params)
        let greeting = Wire.handshake(version: Wire.unsupported)
        let reply = try peer.send(Wire.initialize, greeting)
        let result = try #require(reply?["result"] as? Object)
        #expect(result["protocolVersion"] as? String == Config.legacy.first)
        let waiting = try peer.send(Wire.list)
        #expect(Wire.code(waiting) == .request)
        let ready = try peer.send(Wire.ready, id: nil)
        #expect(ready == nil)
        let listing = try peer.send(Wire.list)
        #expect((listing?["result"] as? Object)?["tools"] is [Object])
        let duplicate = try peer.send(Wire.initialize, greeting)
        #expect(Wire.code(duplicate) == .request)
    }

    @Test("现代请求逐次校验版本和能力，独立于传统握手状态")
    func modern() throws {
        var peer = Peer()
        for meta in [[Config.versionKey: Config.modern] as Object, [Config.capabilitiesKey: Object()] as Object] {
            let invalid = try peer.send(Wire.discover, ["_meta": meta])
            #expect(Wire.code(invalid) == .params)
        }
        var mismatched = Wire.modern
        mismatched[Config.versionKey] = Wire.unsupported
        let rejection = try peer.send(Wire.list, ["_meta": mismatched])
        #expect(Wire.code(rejection) == .version)
        for method in [Wire.discover, Wire.list] {
            let reply = try peer.send(method, ["_meta": Wire.modern])
            let result = try #require(reply?["result"] as? Object)
            #expect(result["resultType"] as? String == "complete")
            #expect(integer(result["ttlMs"]) == Wire.ttlMilliseconds)
            #expect(result["cacheScope"] as? String == Wire.cacheScope)
            let meta = try #require(result["_meta"] as? Object)
            #expect(meta[Config.serverKey] as? [String: String] == Config.info)
            if method == Wire.discover {
                #expect(result["supportedVersions"] as? [String] == [Config.modern] + Config.legacy)
            } else {
                #expect(result["tools"] is [Object])
            }
        }
        let legacy = try peer.send(Wire.list)
        #expect(Wire.code(legacy) == .request)
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var started = [Int](), emitted = [Int](), failures = [RPCError]()

        func work(_ index: Int) -> (Object, Output.Check?) {
            lock.withLock { started.append(index) }
            return (["id": index], nil)
        }

        func record(_ output: Object) {
            lock.withLock { emitted.append(output["id"] as? Int ?? Int.min) }
        }

        func run(_ action: () throws -> Void) {
            do { try action() }
            catch { lock.withLock { failures.append(error as? RPCError ?? .internalError) } }
        }

        var snapshot: (started: [Int], emitted: [Int], failures: [RPCError]) {
            lock.withLock { (started, emitted, failures) }
        }
    }

    /// Calls.drain has a finite shutdown deadline. Keep its wait off the Swift task pool.
    private func drain(_ calls: Calls) async {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                calls.drain()
                done.resume()
            }
        }
    }

    @Test("串行执行，队列满时拒绝额外请求及重复标识，完成后可复用标识")
    func queueLimit() async throws {
        let probe = Probe()
        let calls = Calls { response, _ in probe.record(response) }
        let first = 0
        let allowed = Array(first..<Config.capacity)
        // Each nested job awaits its parent. This fills the queue deterministically
        // without making a worker sleep or wait for another thread.
        try calls.submit(.number(first)) {
            for index in allowed.dropFirst() {
                probe.run { try calls.submit(.number(index)) { probe.work(index) } }
            }
            probe.run { try calls.submit(.number(first)) { probe.work(first) } }
            probe.run { try calls.submit(.number(Config.capacity)) { probe.work(Config.capacity) } }
            return probe.work(first)
        }
        await drain(calls)
        let output = probe.snapshot
        #expect(output.started == allowed)
        #expect(output.emitted == allowed)
        #expect(output.failures == [.request, .busy])
        try calls.submit(.number(first)) { probe.work(first) }
        await drain(calls)
        #expect(probe.snapshot.emitted == allowed + [first])
    }

    @Test("取消正在运行和排队的请求，保留标识同名但类型不同的请求")
    func cancellation() async throws {
        let probe = Probe()
        let calls = Calls { response, _ in probe.record(response) }
        let running = 0, waiting = 1, survivor = 2
        try calls.submit(.number(running)) {
            let reply = probe.work(running)
            probe.run {
                try calls.submit(.number(waiting)) { probe.work(waiting) }
                try calls.submit(.text(String(waiting))) { probe.work(survivor) }
                var peer = Peer(calls: calls)
                for id in [waiting, running] {
                    let response = try peer.send(Wire.cancel, ["requestId": id], id: nil)
                    if response != nil { throw RPCError.request }
                }
            }
            return reply
        }
        await drain(calls)
        let output = probe.snapshot
        #expect(output.failures.isEmpty)
        #expect(output.started == [running, survivor])
        #expect(output.emitted == [survivor])
    }

    @Test("取消只匹配完全相同的请求标识，保留规范等价但编码不同的字符串")
    func cancellationKeepsDistinctUnicodeIDs() async throws {
        let probe = Probe()
        let calls = Calls { response, _ in probe.record(response) }
        let running = 0, survivor = 1, cancelled = 2
        try calls.submit(.number(running)) {
            let reply = probe.work(running)
            probe.run {
                try calls.submit(.text(Wire.composed)) { probe.work(survivor) }
                try calls.submit(.text(Wire.decomposed)) { probe.work(cancelled) }
                var peer = Peer(calls: calls)
                let response = try peer.send(Wire.cancel, ["requestId": Wire.decomposed], id: nil)
                if response != nil { throw RPCError.request }
            }
            return reply
        }
        await drain(calls)
        let output = probe.snapshot
        #expect(output.failures.isEmpty)
        #expect(output.started == [running, survivor])
        #expect(output.emitted == [running, survivor])
    }
}
