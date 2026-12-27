import Foundation
import IsleCore
import IsleStorage
import OSLog

typealias PlanTool = MCPContract.PlanTool

private enum PlanField {
    static let project = "project_id", task = "task_id", done = "completed", open = "open"
    static let request = "request_id", accepted = "accepted"
    static let page: [ToolField] = [.revision, .offset, .limit]
}

extension PlanTool {
    func allowed(by grant: MCPAccess.PlanGrant) -> Bool {
        switch self {
        case .projects: !grant.capabilities.isEmpty
        case .tasks: grant.capabilities.contains(.tasks)
        case .review: grant.capabilities.contains(.review)
        case .propose: grant.capabilities.contains(.proposals)
        }
    }

    private var explanation: String {
        switch self {
        case .propose: "提交单行任务提案供用户在本机审核。重复发送同一提案须沿用 request_id。不会直接创建任务或修改计划。"
        case .projects: "列出已授权计划快照的项目及 revision。续页须带同一 revision。"
        case .tasks: "按项目列出当前快照内的末级任务标题和完成状态。用 \(PlanTool.projects.rawValue) 返回的 project_id 与 revision。"
        case .review: "按项目汇总快照内的未完成和完成数量。用 \(PlanTool.projects.rawValue) 返回的 revision。"
        }
    }

    var definition: Object {
        var schema = Dictionary(uniqueKeysWithValues: PlanField.page.map { ($0.rawValue, $0.schema) })
        var required = self == .projects ? [] : [ToolResult.revision]
        if self == .tasks {
            schema[PlanField.project] = ToolField.revision.schema
            required.append(PlanField.project)
        }
        if self == .propose {
            let uuid = ToolField.revision.schema
            let text: Object = ["type": "string", "minLength": 1, "maxLength": MCPAccess.PlanProposal.titleLimit]
            schema = [PlanField.project: uuid, PlanField.request: uuid, ToolResult.revision: uuid, ToolResult.title: text]
            required = schema.keys.sorted()
        }
        let input: Object = ["type": "object", "properties": schema, "required": required, "additionalProperties": false]
        return ["name": rawValue, "description": explanation, "inputSchema": input,
                "annotations": ["readOnlyHint": self != .propose, "destructiveHint": false,
                                "idempotentHint": true, "openWorldHint": false]]
    }

    struct Input {
        let offset: Int
        let limit: Int
        let revision: UUID?
        let project: UUID?

        init(_ args: Object, tool: PlanTool) throws {
            var fields = Set(PlanField.page.map(\.rawValue))
            if tool == .tasks { fields.insert(PlanField.project) }
            guard Set(args.keys).isSubset(of: fields) else { throw RPCError.params }
            for field in PlanField.page {
                if let value = args[field.rawValue] { try field.validate(value) }
            }
            offset = integer(args[ToolResult.offset]) ?? .zero
            limit = integer(args[ToolField.limit.rawValue]) ?? ToolLimits.page
            revision = (args[ToolResult.revision] as? String).flatMap(UUID.init(uuidString:))
            guard revision != nil || (tool == .projects && offset == .zero) else { throw RPCError.params }
            if tool == .tasks {
                guard let raw = args[PlanField.project] as? String else { throw RPCError.params }
                try ToolField.revision.validate(raw)
                project = UUID(uuidString: raw)
            } else {
                project = nil
            }
        }
    }

    /// Never serialize a grant or the whole snapshot. Scope, pagination
    /// and every field of the reply are checked independently of discovery.
    func payload(_ input: Input, snapshot: MCPAccess.PlanSnapshot) throws -> ToolPayload {
        try Task.checkCancellation()
        let grant = snapshot.grant
        guard allowed(by: grant), input.revision == grant.generation ||
                (self == .projects && input.revision == nil && input.offset == .zero)
        else { throw ToolFailure.planChanged }
        let offset = input.offset, limit = input.limit
        var total = 0
        var page = [Object]()
        func append(_ row: () -> Object) {
            if total >= offset && page.count < limit { page.append(row()) }
            total += 1
        }
        switch self {
        case .propose: throw RPCError.params
        case .projects, .review:
            for project in snapshot.content.projects {
                guard grant.projects.contains(project.id) else { throw ToolFailure.planChanged }
                var info: Object = [PlanField.project: project.id.uuidString, ToolResult.title: project.title]
                if self == .review {
                    guard let summary = project.summary else { throw ToolFailure.planChanged }
                    info[PlanField.open] = summary.open
                    info[PlanField.done] = summary.completed
                }
                append { info }
            }
        case .tasks:
            guard let id = input.project, grant.projects.contains(id) else { throw ToolFailure.planChanged }
            for row in snapshot.content.tasks where row.project == id {
                try Task.checkCancellation()
                append {
                    [PlanField.task: row.id.uuidString, PlanField.project: id.uuidString,
                     ToolResult.title: row.title, PlanField.done: row.completed]
                }
            }
        }
        guard offset <= total else { throw RPCError.params }
        while true {
            try Task.checkCancellation()
            var reply: Object = [ToolResult.items: page, ToolResult.total: total,
                                 ToolResult.revision: grant.generation.uuidString]
            let next = offset + page.count
            if next < total { reply[ToolResult.next] = next }
            let bytes = try ToolResult.encode(reply)
            if bytes.count <= Policy.maxReply { return try ToolPayload(bytes) }
            guard page.count > 1 else { throw ToolFailure.oversized }
            page.removeLast()
        }
    }

    private func proposal(_ args: Object) throws -> MCPAccess.PlanProposal {
        func uuid(_ key: String) throws -> UUID {
            guard let raw = args[key] as? String, let id = UUID(uuidString: raw),
                  raw.uppercased() == id.uuidString else { throw RPCError.params }
            return id
        }
        guard Set(args.keys) == [PlanField.request, ToolResult.revision, PlanField.project, ToolResult.title],
              let title = args[ToolResult.title] as? String else { throw RPCError.params }
        do {
            return try MCPAccess.PlanProposal(id: uuid(PlanField.request), revision: uuid(ToolResult.revision),
                                              project: uuid(PlanField.project), title: title)
        } catch { throw RPCError.params }
    }

    func serve(_ args: Object, access: MCPAccess.Request) -> Object {
        let trace = UUID().uuidString
        let log = ProtocolConfig.logger
        log.info("MCP plan start \(self.rawValue, privacy: .public) \(trace, privacy: .public)")
        let result: Object
        let outcome: MCPAudit.Outcome
        do {
            try Task.checkCancellation()
            if self == .propose {
                let value = try proposal(args)
                let receipt = try ToolPayload(ToolResult.encode([PlanField.request: value.id.uuidString,
                                                                 PlanField.accepted: true]))
                // A successful submission is audited inside the storage
                // transaction. Never reveal review state or return the title.
                try access.submitProposal(value)
                log.info("MCP proposal accepted \(trace, privacy: .public)")
                return receipt.result
            }
            let input = try Input(args, tool: self)
            guard let snapshot = try access.plan() else { throw ToolFailure.planChanged }
            let page = try payload(input, snapshot: snapshot)
            try access.validateForDelivery()
            try Task.checkCancellation()
            result = page.result
            outcome = .allowed
        } catch is CancellationError {
            result = ToolPayload.error(.cancelled)
            outcome = .cancelled
        } catch is RPCError {
            result = ToolPayload.error(.planParams)
            outcome = .failed
        } catch ToolFailure.oversized {
            result = ToolPayload.error(.oversized)
            outcome = .failed
        } catch {
            result = ToolPayload.error(.planChanged)
            outcome = .denied
        }
        do {
            try access.audit(tool: rawValue, outcome: outcome)
            log.info("MCP plan complete \(trace, privacy: .public) outcome=\(outcome.rawValue, privacy: .public)")
            return result
        } catch {
            log.error("MCP plan audit unavailable \(trace, privacy: .public)")
            return ToolPayload.error(.audit)
        }
    }
}
