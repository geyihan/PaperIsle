import Darwin
import Foundation
import Testing
import IsleCore
@testable import IsleStorage
@testable import IsleMCP

@Suite("驻留 MCP 助手与另一进程的计划授权变更")
struct PlanLiveRevocationTests {
    private final class BundleAnchor: NSObject {}
    private enum Fixture {
        static let directory = 0o700, file = 0o600
        static let source = Data("隔离计划来源".utf8)
        static let client = "驻留连接"
        static let project = "合成项目"
        static let task = "仅本次可见任务"
        static let proposal = "合成提案"
        static let library = "隔离提案来源库"
        static let estimate = 30
        static let body = "合成待审正文"
        static let grant = "grant_id", text = "body"
        static let timeout: Int32 = 5_000
        static let exitLimit: DispatchTimeInterval = .seconds(5)
        static var meta: Object {
            [ProtocolConfig.versionKey: ProtocolConfig.modern, ProtocolConfig.capabilitiesKey: Object()]
        }
    }

    /// One request in flight. Wait for its complete frame before changing the
    /// registry, without restarting the helper or changing its environment.
    private func call(_ tool: String, arguments: Object, input: FileHandle, output: FileHandle,
                      denied: Bool = false) throws -> String {
        let id = UUID().uuidString
        let params: Object = ["name": tool, "arguments": arguments, "_meta": Fixture.meta]
        let request: Object = ["jsonrpc": ProtocolConfig.rpc, "id": id, "method": "tools/call", "params": params]
        var bytes = try JSONSerialization.data(withJSONObject: request)
        bytes.append(LineBuffer.delimiter)
        try input.write(contentsOf: bytes)
        var frame = Data()
        var buffer = [UInt8](repeating: .zero, count: ProtocolConfig.chunkBytes)
        var reader = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: .zero)
        repeat {
            let ready = poll(&reader, 1, Fixture.timeout)
            if ready < 0 && errno == EINTR { continue }
            try #require(ready > 0)
            let count = read(output.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            try #require(count > 0)
            frame.append(contentsOf: buffer.prefix(count))
            try #require(frame.count <= ProtocolConfig.maxOutputBytes)
        } while frame.last != LineBuffer.delimiter
        let payload = try #require(try JSONSerialization.jsonObject(with: frame) as? Object)
        try #require(payload["id"] as? String == id)
        let result = try #require(payload["result"] as? Object)
        try #require(result["isError"] as? Bool == denied)
        if denied {
            for name in [Fixture.task, Fixture.project, Fixture.proposal, Fixture.body] {
                #expect(frame.range(of: Data(name.utf8)) == nil)
            }
        }
        return try #require((result["content"] as? [Object])?.first?["text"] as? String)
    }

    @Test func regrantAndCredentialRotationInOneProcess() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: Fixture.directory])
        defer { try? fs.removeItem(at: home) }
        let source = home.appending(path: Policy.PlanSource.file)
        try Fixture.source.write(to: source)
        try fs.setAttributes([.posixPermissions: Fixture.file], ofItemAtPath: source.path)
        let registry = MCPAccess.Registry(home: home)
        let issued = try registry.issue(name: Fixture.client)
        let root = home.appending(path: Fixture.library, directoryHint: .isDirectory)
        let original = Document(title: Fixture.library, body: Fixture.body)
        let book = try LibraryStore.save(original, in: LibraryStore.create(at: root, name: Fixture.library))
        try registry.allow(book, for: issued.client)
        let client = try #require(try registry.catalog().clients.first)
        let citation: Object = [ToolResult.library: book.id.uuidString, ToolResult.revision: book.revision.uuidString,
                                PlanField.document: original.id.uuidString]
        let project = UUID()
        let content = try MCPAccess.PlanExport(projects: [.init(id: project, title: Fixture.project, summary: nil)],
            tasks: [.init(id: UUID(), project: project, title: Fixture.task, completed: false)])
        func grant() throws -> String {
            try registry.publishPlan(content, capabilities: [.tasks, .proposals], for: client,
                                     replacing: registry.planSlot(for: client)).grant.generation.uuidString
        }
        let initial = try grant()
        let bundle = Bundle(for: BundleAnchor.self).bundleURL
        let parent = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        let executable = parent.appending(path: MCPContract.name)
        let attributes = try fs.attributesOfItem(atPath: executable.path)
        try #require(attributes[.type] as? FileAttributeType == .typeRegular)
        let child = Process()
        let input = Pipe(), output = Pipe()
        let noSignal = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try #require(noSignal == .zero)
        child.executableURL = executable
        child.currentDirectoryURL = home
        child.environment = [Policy.homeOverride: home.path, MCPAccess.tokenEnvironment: issued.token, "HOME": home.path]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: .zero)
        child.terminationHandler = { _ in done.signal() }
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        func send(_ tool: PlanTool, _ revision: String, denied: Bool = false) throws -> String {
            var arguments: Object = ["revision": revision, "project_id": project.uuidString]
            if tool == .propose {
                arguments["request_id"] = UUID().uuidString
                arguments["title"] = Fixture.proposal
                arguments[PlanField.minutes] = Fixture.estimate
                arguments[ToolResult.sources] = [citation]
            }
            return try call(tool.rawValue, arguments: arguments, input: input.fileHandleForWriting,
                            output: output.fileHandleForReading, denied: denied)
        }
        #expect(try send(.tasks, initial).contains(Fixture.task))
        try registry.revokePlan(for: client, replacing: registry.planSlot(for: client))
        _ = try send(.tasks, initial, denied: true)
        let next = try grant()
        _ = try send(.tasks, initial, denied: true)
        _ = try send(.propose, initial, denied: true)
        #expect(try send(.tasks, next).contains(Fixture.task))
        _ = try send(.propose, next)
        let pending = try registry.pendingProposals(for: client, at: registry.planSlot(for: client))
        #expect(pending.map(\.title) == [Fixture.proposal])
        #expect(pending.first?.schedule?.estimatedMinutes == Fixture.estimate)
        #expect(pending.first?.sources?.first?.document == original.id)
        func notes(_ tool: NoteTool, _ fields: Object = [:], denied: Bool = false) throws -> String {
            try call(tool.rawValue, arguments: fields, input: input.fileHandleForWriting,
                     output: output.fileHandleForReading, denied: denied)
        }
        func configure(_ enabled: Bool) throws {
            let state = try registry.noteState(for: client, library: book.id)
            try registry.configureNotes(for: client, library: book.id, replacing: state, enabled: enabled)
        }
        _ = try notes(.targets, denied: true)
        try configure(true)
        let generation = try #require(try registry.noteState(for: client, library: book.id).generation)
        #expect(try notes(.targets).contains(generation.uuidString))
        let note: Object = [PlanField.request: UUID().uuidString, Fixture.grant: generation.uuidString,
                            ToolResult.library: book.id.uuidString, ToolResult.revision: book.revision.uuidString,
                            ToolResult.title: Fixture.proposal, Fixture.text: Fixture.body, ToolResult.sources: [citation]]
        let receipt = try notes(.propose, note)
        #expect(!receipt.contains(Fixture.body))
        #expect(try notes(.propose, note) == receipt)
        let state = try registry.noteState(for: client, library: book.id)
        #expect(state.proposals.map(\.body) == [Fixture.body])
        try configure(false)
        _ = try notes(.targets, denied: true)
        try configure(true)
        _ = try notes(.propose, note, denied: true)
        #expect(try send(.tasks, next).contains(Fixture.task))
        _ = try registry.issue(name: Fixture.client, replacing: client)
        _ = try notes(.targets, denied: true)
        _ = try send(.tasks, next, denied: true)
        _ = try send(.propose, next, denied: true)
        try input.fileHandleForWriting.close()
        try #require(done.wait(timeout: .now() + Fixture.exitLimit) == .success)
        #expect(child.terminationStatus == .zero)
        #expect(try Data(contentsOf: source) == Fixture.source)
        #expect(try LibraryStore.load(at: root).revision == book.revision)
    }
}
