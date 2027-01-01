import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Do not coerce booleans, doubles or overflowing JSON numbers to protocol integers.
func integer(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          !CFNumberIsFloatType(n) else { return nil }
    return Int(n.stringValue)
}

enum RequestID: Hashable, Sendable {
    // JSON escapes have already been decoded. Preserve the exact scalar sequence
    // instead of Swift String's canonical equivalence when routing cancellation.
    case number(Int), utf8(Data)

    static func text(_ value: String) -> Self { .utf8(Data(value.utf8)) }

    var value: Any {
        switch self {
        case .number(let number): number
        case .utf8(let bytes): String(decoding: bytes, as: UTF8.self)
        }
    }

    init?(_ raw: Any?) {
        if let n = integer(raw) { self = .number(n) }
        else if let s = raw as? String, s.utf8.count <= ProtocolConfig.identifierBytes { self = .text(s) }
        else { return nil }
    }
}

struct LineBuffer {
    static let delimiter = UInt8(ascii: "\n")
    private var line = Data()
    private var oversized = false

    mutating func append(_ octet: UInt8, receive: (Data?) -> Void) {
        if octet == Self.delimiter {
            receive(oversized ? nil : line)
            line.removeAll(keepingCapacity: true)
            oversized = false
        } else if line.count < ProtocolConfig.lineBytes {
            line.append(octet)
        } else {
            oversized = true
        }
    }
}

/// Control messages remain responsive while a library is being verified. A bounded
/// chain serializes tool work, so only one full snapshot is in flight per process.
final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private let pending = DispatchGroup()
    private var active: [RequestID: Task<Void, Never>] = [:]
    private var tail: Task<Void, Never>?
    private let emit: (Object, Output.Check?) -> Void

    init(emit: @escaping (Object, Output.Check?) -> Void) { self.emit = emit }

    // Transfer the request and its delivery check together. Both use the same
    // admission snapshot, and their JSON objects stay on this one worker.
    func submit(_ key: RequestID, run: sending @escaping () -> (Object, Output.Check?)) throws {
        lock.lock()
        defer { lock.unlock() }
        guard active[key] == nil else { throw RPCError.request }
        guard active.count < ProtocolConfig.capacity else { throw RPCError.busy }
        pending.enter()
        let worker = Task.detached(priority: .userInitiated) { [prior = tail, self] in
            defer {
                lock.withLock {
                    active[key] = nil
                    if active.isEmpty { tail = nil }
                }
                pending.leave()
            }
            await prior?.value
            guard !Task.isCancelled else { return }
            let (response, check) = autoreleasepool(invoking: run)
            // Keep the request cancellable while the output rechecks its files.
            if !Task.isCancelled { emit(response, check) }
        }
        active[key] = worker
        tail = worker
    }

    func cancel(_ key: RequestID) {
        lock.withLock { active[key]?.cancel() }
    }

    func drain() {
        // A command piped into the helper may close stdin before reading stdout.
        if pending.wait(timeout: .now() + ProtocolConfig.shutdownGrace) == .timedOut {
            ProtocolConfig.logger.notice("MCP shutdown with pending requests")
        }
    }
}

final class Output {
    private let lock = NSLock()
    struct Check {
        let access: MCPAccess.Request
        let denied: Object
    }

    // Recheck the contributing libraries and client after image serialization.
    // Never hold the registry lock across I/O.
    static func frame(_ response: Object, check: Check?) throws -> Data {
        var bytes = try JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
        if bytes.count > ToolPayload.outputLimit(for: response) {
            let fallback = RPCError.internalError.response(id: response["id"] ?? NSNull())
            bytes = try JSONSerialization.data(withJSONObject: fallback)
        }
        if let check {
            do { try check.access.validateForDelivery() }
            catch {
                ProtocolConfig.logger.notice("MCP permission changed before delivery")
                bytes = try JSONSerialization.data(withJSONObject: check.denied)
            }
        }
        bytes.append(LineBuffer.delimiter)
        return bytes
    }

    func send(_ response: Object, check: Check? = nil) {
        lock.withLock {
            do {
                let bytes = try Self.frame(response, check: check)
                guard !Task.isCancelled else { return }
                try FileHandle.standardOutput.write(contentsOf: bytes)
            } catch {
                ProtocolConfig.logger.error("MCP output unavailable")
                exit(EXIT_FAILURE)
            }
        }
    }
}

@main
enum StdioServer {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let output = Output()
        let calls = Calls(emit: output.send)
        let key = MCPAccess.Key(ProcessInfo.processInfo.environment[MCPAccess.tokenEnvironment])
        var session = Session(key: key)
        var line = LineBuffer()
        var chunk = [UInt8](repeating: .zero, count: ProtocolConfig.chunkBytes)
        defer { calls.drain() }
        while true {
            let count = read(STDIN_FILENO, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { return }
            for octet in chunk.prefix(count) {
                line.append(octet) { data in
                    autoreleasepool {
                        guard let data else {
                            output.send(RPCError.parse.response())
                            return
                        }
                        if let reply = session.handle(data, calls: calls) { output.send(reply) }
                    }
                }
            }
        }
    }
}
