import Foundation
import IsleCore
import IsleStorage
import OSLog

typealias PlanTool = MCPContract.PlanTool

enum PlanField {
    static let project = "project_id", task = "task_id", done = "completed", open = "open"
    static let request = "request_id", accepted = "accepted"
    static let document = "document_id", day = "planned_day", time = "planned_time"
    static let due = "due_at", minutes = "estimated_minutes"
    static let page: [ToolField] = [.revision, .offset, .limit]
    static let required = [project, request, ToolResult.revision, ToolResult.title]
    static let schedule: Set<String> = [day, time, due, minutes]
    static let proposal = Set(required).union(schedule).union([ToolResult.sources])
    static let references = [ToolResult.library, document, ToolResult.revision]
    static let minimum = 1

    static func id(_ key: String, in args: Object) throws -> UUID {
        guard let raw = args[key] as? String, let id = UUID(uuidString: raw),
              raw.uppercased() == id.uuidString else { throw RPCError.params }
        return id
    }
}

extension MCPAccess.ProposalSource {
    static var schema: Object {
        let fields = PlanField.references
        let properties = Dictionary(uniqueKeysWithValues: fields.map { ($0, ToolField.revision.schema) })
        let item: Object = ["type": "object", "properties": properties, "required": fields,
                            "additionalProperties": false]
        return ["type": "array", "items": item, "minItems": PlanField.minimum, "maxItems": limit,
                "uniqueItems": true, "description": "已授权笔记，document_id 使用检索结果的 topic_id，revision 使用该知识库修订。"]
    }

    static func parse(_ value: Any?) throws -> [Self]? {
        guard let value else { return nil }
        guard let list = value as? [Any], !list.isEmpty, list.count <= limit else { throw RPCError.params }
        let references = try list.map { element -> Self in
            guard let row = element as? Object, Set(row.keys) == Set(PlanField.references) else { throw RPCError.params }
            return try Self(library: PlanField.id(ToolResult.library, in: row),
                            document: PlanField.id(PlanField.document, in: row),
                            revision: PlanField.id(ToolResult.revision, in: row))
        }
        do { try validate(references) } catch { throw RPCError.params }
        return references
    }
}

private extension MCPAccess.PlanSchedule {
    static func parse(_ args: Object) throws -> Self? {
        guard !PlanField.schedule.isDisjoint(with: args.keys) else { return nil }
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let text = value as? String else { throw RPCError.params }
            return text
        }
        let minutes = integer(args[PlanField.minutes])
        guard args[PlanField.minutes] == nil || minutes != nil else { throw RPCError.params }
        // Apply local timezone rules to new submissions in the inbox, after
        // detecting exact retries that may have crossed timezones.
        return try Self(plannedDay: string(PlanField.day), plannedTime: string(PlanField.time),
                        dueAt: string(PlanField.due), estimatedMinutes: minutes)
    }

    func write(to row: inout Object) {
        if let plannedDay { row[PlanField.day] = plannedDay }
        if let plannedTime { row[PlanField.time] = plannedTime }
        if let dueAt { row[PlanField.due] = dueAt }
        if let estimatedMinutes { row[PlanField.minutes] = estimatedMinutes }
    }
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
        case .propose: "提交任务标题及可选排期、估时和来源供本机审核。计划日和时刻按此 Mac 本地时间解释，时刻需同时指定日期。截止时间须带时区。重试时沿用 request_id 和原内容。不会直接创建任务或修改计划。"
        case .projects: "列出已授权计划快照的项目及 revision。续页须带同一 revision。"
        case .tasks: "按项目列出快照内的末级任务标题和状态。另获排期授权时返回已有的本地日期、时刻、截止时间和估时分钟数。用 \(PlanTool.projects.rawValue) 返回的 project_id 与 revision。"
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
            typealias Schedule = MCPAccess.PlanSchedule
            let uuid = ToolField.revision.schema
            let text: Object = ["type": "string", "minLength": PlanField.minimum, "maxLength": MCPAccess.PlanProposal.titleLimit]
            schema = [PlanField.project: uuid, PlanField.request: uuid, ToolResult.revision: uuid, ToolResult.title: text]
            schema[PlanField.day] = ["type": "string", "format": "date", "pattern": Schedule.dayPattern]
            schema[PlanField.time] = ["type": "string", "pattern": Schedule.timePattern]
            schema[PlanField.due] = ["type": "string", "format": "date-time", "maxLength": MCPTime.maxBytes]
            schema[PlanField.minutes] = ["type": "integer", "minimum": Schedule.estimates.lowerBound,
                                         "maximum": Schedule.estimates.upperBound]
            schema[ToolResult.sources] = MCPAccess.ProposalSource.schema
            required = PlanField.required.sorted()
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
                    var item: Object = [PlanField.task: row.id.uuidString, PlanField.project: id.uuidString,
                                        ToolResult.title: row.title, PlanField.done: row.completed]
                    if grant.capabilities.contains(.schedule) { row.schedule?.write(to: &item) }
                    return item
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
        guard PlanField.proposal.isSuperset(of: args.keys),
              let title = args[ToolResult.title] as? String else { throw RPCError.params }
        do {
            return try MCPAccess.PlanProposal(id: PlanField.id(PlanField.request, in: args),
                                              revision: PlanField.id(ToolResult.revision, in: args),
                                              project: PlanField.id(PlanField.project, in: args), title: title,
                                              schedule: MCPAccess.PlanSchedule.parse(args),
                                              sources: MCPAccess.ProposalSource.parse(args[ToolResult.sources]))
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
