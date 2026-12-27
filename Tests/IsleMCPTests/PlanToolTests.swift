import Foundation
import Testing
import IsleCore
@testable import IsleStorage
@testable import IsleMCP

@Suite("MCP 计划查询、提案和撤权")
struct PlanToolTests {
    private enum F {
        static let project = "合成项目甲", other = "合成项目乙", secret = "仅可见任务"
        static let client = "测试客户端"
        static let list = "tools/list", call = "tools/call"
        static let source = Data("模拟原始计划".utf8)
        static let meta: Object = [ProtocolConfig.versionKey: ProtocolConfig.modern,
                                   ProtocolConfig.capabilitiesKey: Object()]
        static let noPlans = MCPContract.tools
    }

    private struct Host {
        let registry: MCPAccess.Registry
        let client: MCPAccess.Client
        let key: MCPAccess.Key
        let testToken: String

        init(_ registry: MCPAccess.Registry, _ name: String = F.client) throws {
            self.registry = registry
            let value = try registry.issue(name: name)
            client = value.client
            testToken = value.token
            key = try #require(MCPAccess.Key(value.token))
        }

        @discardableResult
        func publish(_ capabilities: [MCPAccess.PlanGrant.Capability] = [.review, .tasks],
                     count: Int = 3, title: String = F.secret) throws -> MCPAccess.PlanSnapshot {
            typealias Export = MCPAccess.PlanExport
            let a = UUID(), b = UUID()
            let review = capabilities.contains(.review)
            let projects = [
                Export.Project(id: a, title: F.project, summary: review ? .init(open: count, completed: 0) : nil),
                Export.Project(id: b, title: F.other, summary: review ? .init(open: 0, completed: 1) : nil)
            ]
            var tasks = [Export.Row]()
            if capabilities.contains(.tasks) {
                tasks = (0..<count).map { _ in Export.Row(id: UUID(), project: a, title: title, completed: false) }
                tasks.append(.init(id: UUID(), project: b, title: F.other, completed: true))
            }
            return try registry.publishPlan(Export(projects: projects, tasks: tasks), capabilities: capabilities,
                                            for: client, replacing: registry.planSlot(for: client))
        }

        func revoke() throws {
            try registry.revokePlan(for: client, replacing: registry.planSlot(for: client))
        }

        func message(_ method: String, params: Object = [:], modern: Bool = true,
                     beforeDelivery: (() throws -> Void)? = nil) throws -> Object {
            let lock = NSLock()
            var sent: Data?
            let calls = Calls { reply, check in
                do {
                    try beforeDelivery?()
                    let data = try Output.frame(reply, check: check)
                    lock.withLock { sent = data }
                } catch { Issue.record("交付复核失败") }
            }
            var session = Session(key: key, registry: registry)
            func frame(_ name: String, _ arguments: Object, _ id: Int?) throws -> Object? {
                var body: Object = ["jsonrpc": ProtocolConfig.rpc, "method": name, "params": arguments]
                body["id"] = id
                return session.handle(try JSONSerialization.data(withJSONObject: body), calls: calls)
            }
            var fields = params
            if modern { fields["_meta"] = F.meta }
            else {
                let initParams: Object = ["protocolVersion": MCPContract.preferredLegacy, "capabilities": Object(),
                                          "clientInfo": ["name": "synthetic", "version": "1"]]
                _ = try frame("initialize", initParams, 1)
                _ = try frame("notifications/initialized", [:], nil)
            }
            let response: Object
            if let immediate = try frame(method, fields, 2) {
                response = immediate
            } else {
                calls.drain()
                let data = try #require(lock.withLock { sent })
                response = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
            }
            return try #require(response["result"] as? Object)
        }

        func list(modern: Bool = true, beforeDelivery: (() throws -> Void)? = nil) throws -> Set<String> {
            let result = try message(F.list, modern: modern, beforeDelivery: beforeDelivery)
            let tools = try #require(result["tools"] as? [Object])
            return Set(tools.compactMap { $0["name"] as? String })
        }

        func call(_ tool: PlanTool, _ args: Object = [:], modern: Bool = true, error: Bool = false,
                  beforeDelivery: (() throws -> Void)? = nil) throws -> Object {
            let result = try message(F.call, params: ["name": tool.rawValue, "arguments": args],
                                     modern: modern, beforeDelivery: beforeDelivery)
            #expect(result["isError"] as? Bool == error)
            let text = try #require((result["content"] as? [Object])?.first?["text"] as? String)
            if error {
                #expect(!text.contains(F.secret) && !text.contains(F.project))
                return [:]
            }
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        }
    }

    private func isolated(_ work: (Host) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let source = home.appending(path: Policy.PlanSource.file)
        try F.source.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        try work(Host(MCPAccess.Registry(home: home)))
        #expect(try Data(contentsOf: source) == F.source)
    }

    private final class BundleAnchor: NSObject {}

    /// No process-wide overrides. Launch only the helper beside this test bundle
    /// with a synthetic home and a token generated for that home.
    private func stdio(_ host: Host, _ items: [Object]) throws -> [Object] {
        let bundle = Bundle(for: BundleAnchor.self).bundleURL
        let parent = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        let executable = parent.appending(path: MCPContract.name)
        let attributes = try FileManager.default.attributesOfItem(atPath: executable.path)
        try #require(attributes[.type] as? FileAttributeType == .typeRegular)
        let input = host.registry.home.appending(path: "request-frames")
        let output = host.registry.home.appending(path: "response-frames")
        var data = Data()
        for (index, frame) in items.enumerated() {
            var args = frame
            args["_meta"] = F.meta
            let message: Object = ["jsonrpc": ProtocolConfig.rpc, "id": index,
                                   "method": frame.isEmpty ? F.list : F.call, "params": args]
            data.append(try JSONSerialization.data(withJSONObject: message))
            data.append(LineBuffer.delimiter)
        }
        try data.write(to: input)
        try Data().write(to: output)
        let reader = try FileHandle(forReadingFrom: input)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? reader.close(); try? writer.close() }
        let child = Process()
        child.executableURL = executable
        child.currentDirectoryURL = host.registry.home
        child.environment = [Policy.homeOverride: host.registry.home.path,
                             MCPAccess.tokenEnvironment: host.testToken, "HOME": host.registry.home.path]
        child.standardInput = reader
        child.standardOutput = writer
        child.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in done.signal() }
        try child.run()
        guard done.wait(timeout: .now() + .seconds(10)) == .success else {
            child.terminate()
            Issue.record("隔离助手退出超时")
            return []
        }
        try #require(child.terminationStatus == 0)
        let responses = try Data(contentsOf: output).split(separator: LineBuffer.delimiter)
        try #require(responses.count == items.count)
        var received = [Int: Object]()
        for frame in responses {
            let row = try #require(try JSONSerialization.jsonObject(with: Data(frame)) as? Object)
            let index = try #require(row["id"] as? Int)
            try #require(received[index] == nil && items.indices.contains(index))
            received[index] = try #require(row["result"] as? Object)
        }
        return try items.indices.map { try #require(received[$0]) }
    }

    @Test func isolatedStdio() throws {
        try isolated { host in
            let snapshot = try host.publish()
            let version = snapshot.grant.generation.uuidString
            let project = snapshot.content.projects[0].id.uuidString
            let items: [Object] = [
                [:],
                ["name": PlanTool.projects.rawValue],
                ["name": PlanTool.tasks.rawValue, "arguments": ["revision": version, "project_id": project]],
                ["name": PlanTool.review.rawValue, "arguments": ["revision": version]]
            ]
            for (index, result) in try stdio(host, items).enumerated() {
                if index == .zero {
                    let tools = try #require(result["tools"] as? [Object])
                    #expect(Set(tools.compactMap { $0["name"] as? String }) == F.noPlans.union(MCPContract.planTools.subtracting([PlanTool.propose.rawValue])))
                } else {
                    #expect(result["isError"] as? Bool == false)
                    let text = try #require((result["content"] as? [Object])?.first?["text"] as? String)
                    let payload = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
                    #expect(payload["revision"] as? String == version)
                    #expect(text.contains(F.secret) == (items[index]["name"] as? String == PlanTool.tasks.rawValue))
                }
            }
        }
    }

    private func proposal(_ snapshot: MCPAccess.PlanSnapshot) -> Object {
        ["request_id": UUID().uuidString, "revision": snapshot.grant.generation.uuidString,
         "project_id": snapshot.content.projects[0].id.uuidString, "title": F.secret]
    }

    @Test func proposalsAcrossProcesses() throws {
        try isolated { host in
            let peer = try Host(host.registry, F.other)
            let a = try host.publish([.proposals])
            let b = try peer.publish([.proposals])
            let args = proposal(a)
            let identifier = try #require(args["request_id"] as? String)
            var other = proposal(b)
            other["request_id"] = identifier
            other["title"] = F.other
            func submit(_ client: Host, _ payload: Object, denied: Bool = false) throws {
                let call: Object = ["name": PlanTool.propose.rawValue, "arguments": payload]
                let response = try #require(try stdio(client, [call]).first)
                try #require(response["isError"] as? Bool == denied)
                let text = try #require((response["content"] as? [Object])?.first?["text"] as? String)
                #expect(!text.contains(F.secret) && !text.contains(F.other))
                if !denied {
                    let receipt = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
                    #expect(Set(receipt.keys) == ["accepted", "request_id"])
                    #expect(receipt["accepted"] as? Bool == true)
                    #expect(receipt["request_id"] as? String == identifier)
                }
            }
            func titles(_ client: Host) throws -> [String] {
                let slot = try client.registry.planSlot(for: client.client)
                return try client.registry.pendingProposals(for: client.client, at: slot).map(\.title)
            }
            try submit(host, args)
            try submit(host, args)
            try submit(peer, args, denied: true)
            #expect(try titles(peer).isEmpty)
            try submit(peer, other)
            #expect(try titles(host) == [F.secret])
            #expect(try titles(peer) == [F.other])
            try host.revoke()
            try submit(host, args, denied: true)
            #expect(try titles(peer) == [F.other])
        }
    }

    @Test func proposalRevokedBetweenAdmissionAndDelivery() throws {
        try isolated { host in
            let first = try host.publish([.proposals])
            let request = try host.registry.authorize(host.key)
            try request.pinPlan()
            let next = try host.publish([.proposals])
            let changed = PlanTool.propose.serve(proposal(next), access: request)
            #expect(changed["isError"] as? Bool == true)
            let slot = try host.registry.planSlot(for: host.client)
            #expect(try host.registry.pendingProposals(for: host.client, at: slot).isEmpty)
            _ = try host.call(.propose, proposal(first), error: true)
            _ = try host.call(.propose, proposal(next), error: true, beforeDelivery: { try host.revoke() })
            #expect(try host.registry.currentPlan(for: host.client) == nil)
        }
    }

    @Test func proposalLifecycle() throws {
        try isolated { host in
            let snapshot = try host.publish([.proposals])
            #expect(try host.list() == F.noPlans.union(["list_plan_projects", "submit_plan_proposal"]))
            let definition = PlanTool.propose.definition
            let annotations = try #require(definition["annotations"] as? [String: Bool])
            #expect(annotations["readOnlyHint"] == false && annotations["idempotentHint"] == true)
            let slot = try host.registry.planSlot(for: host.client)
            let args = proposal(snapshot)
            let accepted = try host.call(.propose, args, modern: false)
            #expect(Set(accepted.keys) == ["accepted", "request_id"])
            #expect(accepted["accepted"] as? Bool == true)
            let again = try host.call(.propose, args)
            #expect(try ToolResult.encode(accepted) == ToolResult.encode(again))
            let pending = try host.registry.pendingProposals(for: host.client, at: slot)
            try #require(pending.count == 1)
            #expect(pending[0].title == F.secret)
            var changed = args
            changed["title"] = F.other
            _ = try host.call(.propose, changed, error: true)
            #expect(throws: CancellationError.self) {
                try host.registry.consumeProposal(pending[0], for: host.client, at: slot) { _ in throw CancellationError() }
            }
            #expect(try host.registry.pendingProposals(for: host.client, at: slot) == pending)
            var approved = 0
            try host.registry.consumeProposal(pending[0], for: host.client, at: slot) { _ in approved += 1 }
            #expect(throws: Problem.self) {
                try host.registry.consumeProposal(pending[0], for: host.client, at: slot) { _ in approved += 1 }
            }
            #expect(approved == 1)
            let replay = try host.call(.propose, args)
            #expect(try ToolResult.encode(accepted) == ToolResult.encode(replay))
            #expect(try host.registry.pendingProposals(for: host.client, at: slot).isEmpty)
            #expect(try host.registry.currentPlan(for: host.client) == snapshot)
            let stamp = try #require(slot.file)
            let inbox = MCPAccess.PlanInboxFile.name(client: host.client.id, snapshot: stamp)
            let file = host.registry.home.appending(path: inbox)
            #expect(try Data(contentsOf: file).range(of: Data(F.secret.utf8)) == nil)
            try host.revoke()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            _ = try host.call(.propose, args, error: true)
        }
    }

    @Test func proposalScopeAndReplay() throws {
        try isolated { host in
            let disabled = try host.publish()
            _ = try host.call(.propose, proposal(disabled), error: true)
            let snapshot = try host.publish([.proposals, .tasks])
            let args = proposal(snapshot)
            let slot = try host.registry.planSlot(for: host.client)
            let peer = try Host(host.registry, F.other)
            try peer.publish([.proposals])
            _ = try peer.call(.propose, args, error: true)
            for (key, value) in [("title", ""), ("title", "a\nb"), ("request_id", "bad"), ("project_id", "bad"),
                                 ("revision", UUID().uuidString), ("project_id", UUID().uuidString),
                                 ("path", "extra"), ("note", F.other)] {
                var bad = args
                bad[key] = value
                _ = try host.call(.propose, bad, error: true)
            }
            #expect(try host.registry.pendingProposals(for: host.client, at: slot).isEmpty)
            _ = try host.call(.propose, args)
            let item = try #require(try host.registry.pendingProposals(for: host.client, at: slot).first)
            try host.publish([.proposals])
            #expect(throws: Problem.self) {
                try host.registry.consumeProposal(item, for: host.client, at: slot) { _ in Issue.record("不能核准旧提案") }
            }
            _ = try host.call(.propose, args, error: true)
            let next = try host.registry.planSlot(for: host.client)
            #expect(try host.registry.pendingProposals(for: host.client, at: next).isEmpty)
        }
    }

    @Test func proposalAuditFailureAndCorruptInbox() throws {
        try isolated { host in
            let snapshot = try host.publish([.proposals])
            let args = proposal(snapshot)
            let slot = try host.registry.planSlot(for: host.client)
            let stamp = try #require(slot.file)
            let name = MCPAccess.PlanInboxFile.name(client: host.client.id, snapshot: stamp)
            let inbox = host.registry.home.appending(path: name)
            let audit = host.registry.home.appending(path: MCPAudit.Rule.directory)
                .appending(path: MCPAudit.Rule.planFile)
            _ = try host.call(.projects)
            let original = try Data(contentsOf: audit)
            let initial = try Data(contentsOf: inbox)
            try Data("broken".utf8).write(to: audit)
            _ = try host.call(.propose, args, error: true)
            #expect(try Data(contentsOf: inbox) == initial)
            try original.write(to: audit)
            _ = try host.call(.propose, args)
            let replacement = try Data(contentsOf: inbox)
            try replacement.write(to: inbox, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inbox.path)
            _ = try host.call(.propose, args, error: true)
            try FileManager.default.removeItem(at: inbox)
            _ = try host.call(.propose, args, error: true)
            #expect(!FileManager.default.fileExists(atPath: inbox.path))
            #expect(try host.registry.currentPlan(for: host.client) == snapshot)
        }
    }

    @Test func discoveryAndRights() throws {
        try isolated { host in
            #expect(try host.list() == F.noPlans)
            _ = try host.call(.projects, error: true)
            let saved = try host.publish([.review])
            let visible = F.noPlans.union(["list_plan_projects", "get_plan_review"])
            for modern in [false, true] {
                #expect(try host.list(modern: modern) == visible)
                let projects = try host.call(.projects, modern: modern)
                #expect(projects["revision"] as? String == saved.grant.generation.uuidString)
                let revision = saved.grant.generation.uuidString
                let review = try host.call(.review, ["revision": revision], modern: modern)
                let groups = try #require(review["items"] as? [Object])
                #expect(groups.count == 2)
                #expect(groups[0]["open"] as? Int == 3)
                #expect(groups[1]["completed"] as? Int == 1)
                #expect(Set(groups[0].keys) == ["open", "completed", "project_id", "title"])
                _ = try host.call(.tasks, ["revision": revision, "project_id": saved.content.projects[0].id.uuidString],
                                  modern: modern, error: true)
            }
            try host.publish([.tasks])
            #expect(try host.list() == F.noPlans.union(["list_plan_projects", "list_plan_tasks"]))
            try host.revoke()
            #expect(try host.list() == F.noPlans)
        }
    }

    @Test func pagesAndIsolation() throws {
        try isolated { host in
            let snapshot = try host.publish()
            let version = snapshot.grant.generation.uuidString
            let project = snapshot.content.projects[0].id.uuidString
            let args: Object = ["revision": version, "project_id": project, "limit": 2]
            let first = try host.call(.tasks, args)
            #expect(first["total"] as? Int == 3)
            #expect(first["next_offset"] as? Int == 2)
            let rows = try #require(first["items"] as? [Object])
            #expect(rows.count == 2)
            #expect(rows.allSatisfy { $0["title"] as? String == F.secret })
            #expect(Set(rows[0].keys) == ["project_id", "task_id", "title", "completed"])
            var next = args
            next["offset"] = 2
            let last = try host.call(.tasks, next)
            #expect(last["next_offset"] == nil)
            #expect((last["items"] as? [Object])?.count == 1)
            let other = try Host(host.registry, "另一个客户端")
            let foreign = try other.publish()
            _ = try other.call(.tasks, args, error: true)
            _ = try other.call(.tasks, ["project_id": project, "revision": foreign.grant.generation.uuidString], error: true)
            try host.publish()
            _ = try host.call(.tasks, next, error: true)
            _ = try host.call(.projects, ["offset": 1, "revision": version], error: true)
        }
    }

    @Test func inputValidation() throws {
        try isolated { host in
            let value = try host.publish()
            let revision = value.grant.generation.uuidString
            let project = value.content.projects[0].id.uuidString
            let bad: [Object] = [["offset": 1], ["offset": -1], ["limit": 0], ["limit": ToolLimits.maxPage + 1],
                                 ["offset": true], ["limit": 1.25], ["revision": "bogus"], ["client": F.client],
                                 ["revision": NSNull()], ["revision": revision, "offset": 3], ["project_id": project]]
            for args in bad { _ = try host.call(.projects, args, error: true) }
            _ = try host.call(.tasks, ["project_id": project], error: true)
            _ = try host.call(.tasks, ["revision": revision], error: true)
            _ = try host.call(.review, [:], error: true)
            _ = try host.call(.review, ["revision": revision, "project_id": project], error: true)
        }
    }

    @Test func byteBudget() throws {
        try isolated { host in
            let title = String(repeating: "𠮷", count: Policy.PlanSource.maxTitle)
            let saved = try host.publish(count: ToolLimits.maxPage, title: title)
            let page = try host.call(.tasks, ["project_id": saved.content.projects[0].id.uuidString,
                                              "revision": saved.grant.generation.uuidString, "limit": ToolLimits.maxPage])
            let rows = try #require(page["items"] as? [Object])
            #expect(rows.count < ToolLimits.maxPage && !rows.isEmpty)
            #expect(page["next_offset"] as? Int == rows.count)
            #expect(try ToolResult.encode(page).count <= Policy.maxReply)
        }
    }

    @Test func revokeInFlight() throws {
        try isolated { host in
            try host.publish()
            #expect(try host.list(beforeDelivery: { try host.revoke() }) == F.noPlans)
            try host.publish()
            _ = try host.call(.projects, error: true, beforeDelivery: { try host.revoke() })
            try host.publish()
            let request = try host.registry.authorize(host.key)
            try request.pinPlan()
            try host.publish()
            let result = PlanTool.projects.serve([:], access: request)
            #expect(result["isError"] as? Bool == true)
            #expect(throws: Problem.self) { try request.validateForDelivery() }
        }
    }

    @Test func auditAndDocumentCompatibility() throws {
        try isolated { host in
            try host.publish()
            let dir = host.registry.home.appending(path: MCPAudit.Rule.directory)
            let docs = dir.appending(path: MCPAudit.Rule.file)
            let plans = dir.appending(path: MCPAudit.Rule.planFile)
            let result = try host.message(F.call, params: ["name": "list_libraries"])
            #expect(result["isError"] as? Bool == false)
            let previous = try Data(contentsOf: docs)
            _ = try host.call(.projects)
            #expect(try Data(contentsOf: docs) == previous)
            let recent = try MCPAudit.Store(home: host.registry.home).recent()
            #expect(Set(recent.map(\.tool)) == ["list_libraries", "list_plan_projects"])
            let raw = try Data(contentsOf: plans)
            for privateValue in [F.client, F.project, F.secret, host.registry.home.path, host.client.digest] {
                #expect(raw.range(of: Data(privateValue.utf8)) == nil)
            }
            try Data("broken".utf8).write(to: plans)
            _ = try host.call(.projects, error: true)
            let stillWorks = try host.message(F.call, params: ["name": "list_libraries"])
            #expect(stillWorks["isError"] as? Bool == false)
        }
    }
}
