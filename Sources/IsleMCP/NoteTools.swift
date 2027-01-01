import Foundation
import IsleCore
import IsleStorage
import OSLog

typealias NoteTool = MCPContract.NoteTool

private enum NoteField {
    static let grant = "grant_id", body = "body"
    static let required = [PlanField.request, grant, ToolResult.library, ToolResult.revision, ToolResult.title, body]
    static let fields = Set(required).union([ToolResult.sources])
    static let targets = "列出当前客户端可提交笔记提案的知识库和授权标识。另用 list_libraries 获取各库的 revision。"
    static let propose = "提交笔记供本机审核，正文最多 \(MCPAccess.NoteProposal.bodyBytes) UTF-8 字节。不会直接写入知识库。使用 list_note_targets 的 grant_id，重试时沿用 request_id 和原内容。"
}

extension NoteTool {
    var definition: Object {
        let writes = self == .propose
        var fields = Object()
        if writes {
            for name in [PlanField.request, NoteField.grant, ToolResult.library, ToolResult.revision] {
                fields[name] = ToolField.revision.schema
            }
            fields[ToolResult.title] = ["type": "string", "minLength": PlanField.minimum,
                                        "maxLength": MCPAccess.NoteProposal.titleLimit]
            fields[NoteField.body] = ["type": "string", "minLength": PlanField.minimum,
                                      "maxLength": min(MCPAccess.NoteProposal.bodyLimit, MCPAccess.NoteProposal.bodyBytes)]
            fields[ToolResult.sources] = MCPAccess.ProposalSource.schema
        }
        let schema: Object = ["type": "object", "properties": fields, "additionalProperties": false,
                              "required": writes ? NoteField.required : []]
        return ["name": rawValue, "description": writes ? NoteField.propose : NoteField.targets, "inputSchema": schema,
                "annotations": ["readOnlyHint": !writes, "destructiveHint": false,
                                "idempotentHint": true, "openWorldHint": false]]
    }

    private func proposal(_ args: Object) throws -> MCPAccess.NoteProposal {
        guard NoteField.fields.isSuperset(of: args.keys), let title = args[ToolResult.title] as? String,
              let body = args[NoteField.body] as? String else { throw RPCError.params }
        do {
            return try MCPAccess.NoteProposal(id: PlanField.id(PlanField.request, in: args),
                grant: PlanField.id(NoteField.grant, in: args), library: PlanField.id(ToolResult.library, in: args),
                revision: PlanField.id(ToolResult.revision, in: args), title: title, body: body,
                sources: MCPAccess.ProposalSource.parse(args[ToolResult.sources]))
        } catch { throw RPCError.params }
    }

    func serve(_ args: Object, access: MCPAccess.Request) -> Object {
        let trace = UUID().uuidString
        let log = ProtocolConfig.logger
        log.info("MCP note start \(self.rawValue, privacy: .public) \(trace, privacy: .public)")
        let result: Object
        let outcome: MCPAudit.Outcome
        do {
            try Task.checkCancellation()
            if self == .propose {
                let value = try proposal(args)
                let receipt = try ToolPayload(ToolResult.encode([PlanField.request: value.id.uuidString,
                                                                 PlanField.accepted: true]))
                // The successful audit is part of the inbox transaction.
                try access.submitNote(value)
                log.info("MCP note accepted \(trace, privacy: .public)")
                return receipt.result
            }
            guard args.isEmpty else { throw RPCError.params }
            let targets = try access.noteTargets()
            guard !targets.isEmpty else { throw ToolFailure.noteChanged }
            let rows = targets.sorted { $0.key.uuidString < $1.key.uuidString }.map {
                [ToolResult.library: $0.key.uuidString, NoteField.grant: $0.value.uuidString]
            }
            let page = try ToolPayload(ToolResult.encode([ToolResult.items: rows, ToolResult.total: rows.count]))
            try access.validateForDelivery()
            try Task.checkCancellation()
            result = page.result
            outcome = .allowed
        } catch is CancellationError {
            result = ToolPayload.error(.cancelled)
            outcome = .cancelled
        } catch is RPCError {
            result = ToolPayload.error(.noteParams)
            outcome = .failed
        } catch {
            result = ToolPayload.error(.noteChanged)
            outcome = .denied
        }
        do {
            try access.audit(tool: rawValue, outcome: outcome)
            log.info("MCP note complete \(trace, privacy: .public) outcome=\(outcome.rawValue, privacy: .public)")
            return result
        } catch {
            log.error("MCP note audit unavailable \(trace, privacy: .public)")
            return ToolPayload.error(.audit)
        }
    }
}
