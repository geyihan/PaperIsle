import Darwin
import Foundation
import IsleCore
import IsleStorage
import OSLog

/// A capability check only. The request set has no tool-call method or user input.
enum MCPProbe {
    private typealias JSON = [String: Any]
    private enum Request: String {
        case discover = "server/discover", list = "tools/list"
        case initialize, initialized = "notifications/initialized"

        func line(_ parameters: JSON? = nil) throws -> Data {
            var request: JSON = ["jsonrpc": MCPContract.rpc, "method": rawValue]
            if self != .initialized { request["id"] = rawValue }
            if let parameters { request["params"] = parameters }
            var bytes = try JSONSerialization.data(withJSONObject: request, options: .withoutEscapingSlashes)
            bytes.append(Limits.newline)
            return bytes
        }
    }

    private enum ProtocolPath: String { case modern, legacy }

    private enum Limits {
        static let timeout: Duration = .seconds(5)
        static let grace: DispatchTimeInterval = .milliseconds(150)
        static let pause: TimeInterval = 0.01
        static let chunk = 8 * 1024
        static let response = 64 * 1024
        static let newline = UInt8(ascii: "\n")
        static let complete = "complete"
        static let clientName = "paperisle-probe"
        static let discovery: [Request] = [.discover, .list]
        static let failed = Problem("无法启动纸屿 MCP 服务或读取响应，请检查应用程序是否完整。")
        static let timedOut = Problem("MCP 服务检测超时，已停止本次检测。")
        static let incompatible = Problem("MCP 服务发现失败，版本或只读工具清单与当前纸屿不匹配。")
        static let handshake = Problem("MCP \(MCPContract.preferredLegacy) 初始化失败，未能确认协议版本和服务身份。")
        static let catalog = Problem("MCP \(MCPContract.preferredLegacy) 初始化后未返回完整的只读工具清单。")
        static let cancelled = Problem("已取消 MCP 服务检测。")
        static let log = Logger(subsystem: Policy.subsystem, category: "mcp-probe")
    }

    static func verify(helper: URL) throws -> Int {
        try verify(helper: helper, timeout: Limits.timeout)
    }

    // A reused URL can retain resource values for a file that has since been replaced.
    static func isExecutable(_ file: URL) -> Bool {
        guard file.lastPathComponent == MCPContract.name, let path = try? MCPAccess.direct(file) else { return false }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var state = stat()
        return fstat(fd, &state) == 0 && state.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    static func verify(helper: URL, timeout: Duration) throws -> Int {
        let trace = UUID().uuidString
        var stage = ProtocolPath.modern
        Limits.log.info("MCP check started \(trace, privacy: .public)")
        do {
            guard timeout > .zero, timeout <= Limits.timeout else { throw Limits.failed }
            // Each path starts a clean process. A legacy client must initialize first.
            let deadline = ContinuousClock.now + timeout
            let count = try validate(exchange(helper, path: stage, deadline: deadline))
            stage = .legacy
            let catalog = try exchange(helper, path: stage, deadline: deadline)
            try validateLegacyCatalog(catalog)
            try Task.checkCancellation()
            Limits.log.info("MCP check passed \(trace, privacy: .public) tools=\(count)")
            return count
        } catch {
            Limits.log.error("MCP check failed \(trace, privacy: .public) stage=\(stage.rawValue, privacy: .public)")
            if error is CancellationError { throw Limits.cancelled }
            throw (error as? Problem) ?? Limits.failed
        }
    }

    static func requests() throws -> Data {
        let meta: JSON = [MCPContract.versionKey: MCPContract.modern, MCPContract.capabilitiesKey: JSON()]
        return try Limits.discovery.reduce(into: Data()) { $0.append(try $1.line(["_meta": meta])) }
    }

    static func initializeRequest() throws -> Data {
        try Request.initialize.line(["protocolVersion": MCPContract.preferredLegacy, "capabilities": JSON(),
                                     "clientInfo": ["name": Limits.clientName, "version": MCPContract.version]])
    }

    static func initializedRequests() throws -> Data {
        try Request.initialized.line() + Request.list.line()
    }

    private static func send(_ data: Data, to writer: FileHandle) throws {
        // Nonblocking writes up to PIPE_BUF are atomic. An early exit or a full
        // pipe fails the probe without blocking the task or signalling the app.
        guard !data.isEmpty, data.count <= PIPE_BUF else { throw Limits.failed }
        let written = data.withUnsafeBytes { write(writer.fileDescriptor, $0.baseAddress, $0.count) }
        guard written == data.count else { throw Limits.failed }
    }

    private static func exchange(_ helper: URL, path: ProtocolPath, deadline: ContinuousClock.Instant) throws -> Data {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Limits.timedOut }
        guard isExecutable(helper) else { throw Limits.failed }
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer { try? writer.close(); try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Limits.failed }
        var initializing = path == .legacy
        try send(initializing ? initializeRequest() : requests(), to: writer)
        if !initializing { try writer.close() }
        let process = Process()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        process.executableURL = helper
        process.currentDirectoryURL = helper.deletingLastPathComponent()
        // Even an accidental registry read must fail closed, never fall back to the user's home.
        process.environment = [Policy.homeOverride: ""]
        process.standardInput = input.fileHandleForReading
        process.standardOutput = output.fileHandleForWriting
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + Limits.grace) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + Limits.grace)
                }
            }
        }
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        var result = Data(), chunk = [UInt8](repeating: 0, count: Limits.chunk)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                guard result.count + count <= Limits.response else {
                    throw path == .modern ? Limits.incompatible : (initializing ? Limits.handshake : Limits.catalog)
                }
                result.append(contentsOf: chunk.prefix(count))
                if initializing && result.contains(Limits.newline) {
                    try validateHandshake(result)
                    try Task.checkCancellation()
                    try send(initializedRequests(), to: writer)
                    try writer.close()
                    initializing = false
                    result.removeAll(keepingCapacity: true)
                }
            } else if count == 0, !process.isRunning {
                guard !initializing else { throw Limits.handshake }
                guard process.terminationStatus == EXIT_SUCCESS else { throw Limits.failed }
                return result
            } else {
                guard count == 0 || errno == EAGAIN || errno == EINTR else { throw Limits.failed }
                Thread.sleep(forTimeInterval: Limits.pause)
            }
        }
        throw Limits.timedOut
    }

    private static func response(_ bytes: Data, for method: Request, invalid: Problem) throws -> JSON {
        guard bytes.count <= Limits.response, bytes.last == Limits.newline,
              !bytes.dropLast().contains(Limits.newline), String(data: bytes, encoding: .utf8) != nil,
              let message = try? JSONSerialization.jsonObject(with: bytes) as? JSON,
              message["jsonrpc"] as? String == MCPContract.rpc, message["error"] == nil,
              message["id"] as? String == method.rawValue, let result = message["result"] as? JSON else {
            throw invalid
        }
        return result
    }

    static func validateHandshake(_ bytes: Data) throws {
        let result = try response(bytes, for: .initialize, invalid: Limits.handshake)
        guard result["protocolVersion"] as? String == MCPContract.preferredLegacy,
              let server = result["serverInfo"] as? JSON,
              server["name"] as? String == MCPContract.name, server["version"] as? String == MCPContract.version,
              let capabilities = result["capabilities"] as? JSON, capabilities["tools"] is JSON else {
            throw Limits.handshake
        }
    }

    static func validateLegacyCatalog(_ bytes: Data) throws {
        let result = try response(bytes, for: .list, invalid: Limits.catalog)
        try validateTools(result, invalid: Limits.catalog)
    }

    private static func validateTools(_ result: JSON, invalid: Problem) throws {
        guard result["nextCursor"] == nil, let tools = result["tools"] as? [JSON],
              tools.count == MCPContract.tools.count,
              Set(tools.compactMap { $0["name"] as? String }) == MCPContract.tools else { throw invalid }
        for tool in tools {
            guard let hints = tool["annotations"] as? JSON,
                  let readOnly = hints["readOnlyHint"] as? NSNumber,
                  CFGetTypeID(readOnly) == CFBooleanGetTypeID(), readOnly.boolValue else { throw invalid }
        }
    }

    static func validate(_ bytes: Data) throws -> Int {
        guard bytes.count <= Limits.response, bytes.last == Limits.newline,
              String(data: bytes, encoding: .utf8) != nil else { throw Limits.incompatible }
        let lines = bytes.dropLast().split(separator: Limits.newline, omittingEmptySubsequences: false)
        var expected = Set(Limits.discovery)
        guard lines.count == expected.count else { throw Limits.incompatible }
        for line in lines {
            guard let message = try? JSONSerialization.jsonObject(with: Data(line)) as? JSON,
                  message["jsonrpc"] as? String == MCPContract.rpc, message["error"] == nil,
                  let id = message["id"] as? String, let request = Request(rawValue: id),
                  expected.remove(request) != nil, let result = message["result"] as? JSON,
                  result["resultType"] as? String == Limits.complete,
                  result["cacheScope"] as? String == MCPContract.catalogScope,
                  let ttl = result["ttlMs"] as? NSNumber, CFGetTypeID(ttl) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(ttl), ttl.stringValue == String(MCPContract.catalogTTLMilliseconds),
                  let meta = result["_meta"] as? JSON, let server = meta[MCPContract.serverKey] as? JSON,
                  server["name"] as? String == MCPContract.name,
                  server["version"] as? String == MCPContract.version else { throw Limits.incompatible }
            switch request {
            case .discover:
                guard let versions = result["supportedVersions"] as? [String], versions.contains(MCPContract.modern),
                      let capabilities = result["capabilities"] as? JSON, capabilities["tools"] is JSON else {
                    throw Limits.incompatible
                }
            case .list:
                try validateTools(result, invalid: Limits.incompatible)
            case .initialize, .initialized:
                throw Limits.incompatible
            }
        }
        return MCPContract.tools.count
    }
}
