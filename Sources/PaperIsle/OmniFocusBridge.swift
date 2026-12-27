import AppKit
import Darwin
import Foundation
import IsleCore
import OSLog

/// Only this adapter knows about OmniFocus' local scripting dictionary. It never
/// receives a library path, an MCP grant, a script from a document or a full file.
struct OmniFocusBridge: TaskDestination {
    typealias Transport = @Sendable (Data) throws -> Data
    private let transport: Transport
    private let writer: OmniTaskWriter

    init() {
        writer = OmniTaskWriter()
        transport = { input in
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) != nil else {
                throw TaskNotCreated("未找到 OmniFocus 4。请安装支持脚本自动化的 Mac 版 OmniFocus 4 Pro。")
            }
            return try OmniFocusScript.run(input)
        }
    }

    init(transport: @escaping Transport) {
        self.transport = transport
        writer = OmniTaskWriter(transport: transport)
    }

    private enum Operation: String, Encodable { case create, statuses }
    private struct Input: Encodable {
        let operation: Operation
        let title: String?, note: String?, project: String?, tags: [String]?, due: Date?
        let ids: [String]?

        init(_ request: TaskSubmission) {
            operation = .create
            title = request.title
            note = request.note
            project = request.project
            tags = request.tags
            due = request.due
            ids = nil
        }

        init(_ ids: [String]) {
            operation = .statuses
            title = nil
            note = nil
            project = nil
            tags = nil
            due = nil
            self.ids = ids
        }
    }

    private struct Reply: Decodable {
        struct Item: Decodable {
            let id: String
            let status: TaskLinkStatus
        }
        enum Failure: String, Decodable {
            case permission, unavailable, project, tag, partial
        }
        let failure: Failure?
        let id: String?
        let items: [Item]?
    }

    /// A project action carries only the approved fields. Validate the route
    /// independently of the meeting view and never accept an update or a note.
    func createMeetingTask(_ change: OmniTaskChange) async throws -> TaskReceipt {
        guard change.id == nil, change.before == nil, change.note == nil,
              let target = change.execution?.destination, target.modified != nil, change.after.projectID == target.id,
              change.after.parentID == nil, !change.after.completed, change.after.recurrence == nil, change.after.flagged == nil,
              change.reviewCreation == nil else { throw TaskNotCreated(MeetingActionPolicy.changed.message) }
        return try await writer.write(change)
    }

    func create(_ request: TaskSubmission) async throws -> TaskReceipt {
        do { try request.validate() }
        catch { throw TaskNotCreated(error.localizedDescription) }
        if let selected = request.selectedIDs {
            let values = OmniTaskValues(title: request.title, projectID: selected.projectIDs.first,
                                        parentID: nil, tagIDs: selected.tagIDs, planned: nil,
                                        due: request.due, completed: false)
            return try await writer.write(OmniTaskChange(id: nil, before: nil, after: values, note: request.note))
        }
        let reply = try await exchange(Input(request))
        guard let id = reply.id, TaskLinkPolicy.validID(id), !TaskLinkPolicy.isOccurrenceID(id), reply.items == nil else {
            throw OmniFocusScript.uncertain
        }
        return TaskReceipt(id: id)
    }

    func statuses(_ ids: [String]) async throws -> [String: TaskLinkStatus] {
        guard !ids.isEmpty, ids.count <= TaskLinkPolicy.maxPerDocument,
              ids.allSatisfy(TaskLinkPolicy.validID), Set(ids).count == ids.count else {
            throw Problem("关联任务标识为空、重复、格式异常或数量超限。")
        }
        let reply = try await exchange(Input(ids))
        guard reply.id == nil, let items = reply.items, items.count == ids.count,
              Set(items.map(\.id)) == Set(ids) else { throw OmniFocusScript.unreadable }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.status) })
    }

    private func exchange(_ input: Input) async throws -> Reply {
        let trace = UUID().uuidString
        let op = input.operation.rawValue
        let log = OmniFocusScript.log
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard !Task.isCancelled, let data = try? encoder.encode(input), data.count <= OmniFocusScript.inputLimit else {
            throw TaskNotCreated("任务请求已取消、超出容量或无法编码。")
        }
        log.info("OmniFocus start \(trace, privacy: .public) operation=\(op, privacy: .public)")
        do {
            // Once sent, always collect the receipt, even if the panel closes.
            let kind: OmniAutomation.Request = input.operation == .create ? .taskWrite : .standard
            let output = try await OmniAutomation.perform(kind) { try transport(data) }
            // Creation returns one identifier or one failure code. Check the
            // wire shape before decoding can hide null, extra or duplicate
            // members and make an ambiguous receipt release the reservation.
            guard output.count <= OmniFocusScript.outputLimit,
                  input.operation != .create || OmniReceiptEnvelope.matches(output, fields: OmniWritePolicy.one),
                  let reply = try? JSONDecoder().decode(Reply.self, from: output),
                  reply.failure == nil || (reply.id == nil && reply.items == nil) else {
                throw OmniFocusScript.uncertain
            }
            if let failure = reply.failure {
                log.error("OmniFocus rejected \(trace, privacy: .public) reason=\(failure.rawValue, privacy: .public)")
                switch failure {
                case .permission:
                    throw TaskNotCreated("无法控制 OmniFocus。请在系统设置的“隐私与安全性 → 自动化”中允许纸屿控制 OmniFocus。")
                case .project:
                    throw TaskNotCreated("请填写唯一且完全匹配的项目名。已完成或已放弃的项目不可用。")
                case .tag:
                    throw TaskNotCreated("请检查每个标签名。标签必须存在、完全匹配、无重名且未隐藏。")
                case .unavailable:
                    throw TaskNotCreated("无法访问 OmniFocus 默认数据库。请检查 OmniFocus 4 Pro 授权，打开数据库后再试。")
                case .partial:
                    throw OmniFocusScript.uncertain
                }
            }
            log.info("OmniFocus reply \(trace, privacy: .public)")
            return reply
        } catch {
            log.error("OmniFocus failed \(trace, privacy: .public) operation=\(op, privacy: .public)")
            if let rejection = error as? TaskNotCreated { throw rejection }
            if input.operation == .statuses { throw OmniFocusScript.unreadable }
            throw (error as? Problem) ?? OmniFocusScript.uncertain
        }
    }
}
