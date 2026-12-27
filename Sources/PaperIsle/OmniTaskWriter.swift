import AppKit
import Foundation
import IsleCore
import OSLog

enum OmniRescheduleMode: String, Codable, Equatable, Sendable {
    case planOnly
    case dueOnly
    case shiftBoth
}

/// Only the fields exposed by the task editor can participate in write-back.
/// Planned and due values are the original remote instants, not calendar buckets.
struct OmniTaskValues: Codable, Equatable, Sendable {
    var title: String
    var projectID: String?
    var parentID: String?
    var tagIDs: [String]
    var planned: Date?
    var due: Date?
    var completed: Bool
    var recurrence: OmniRepeatRule? = nil
    var estimatedMinutes: Int? = nil
    var flagged: Bool? = nil

    func validate() throws {
        try PlanPolicy.check(title, "任务名称", limit: PlanPolicy.maxTitle)
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(due)
        try recurrence?.validate()
        if let estimatedMinutes, !PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) {
            throw PlanPolicy.invalid
        }
        guard [projectID, parentID].compactMap({ $0 }).allSatisfy(TaskLinkPolicy.validID),
              tagIDs.count <= PlanPolicy.maxTags, tagIDs.allSatisfy(TaskLinkPolicy.validID),
              Set(tagIDs).count == tagIDs.count else { throw PlanPolicy.invalid }
    }
}

extension OmniCatalog {
    func descendantEdges(of id: String) -> [String: String] {
        let children = Dictionary(grouping: parents.keys, by: { parents[$0] })
        var stack = [id], edges = [String: String]()
        while let parent = stack.popLast() {
            for child in children[parent] ?? [] where edges[child] == nil {
                edges[child] = parent
                stack.append(child)
            }
        }
        return edges
    }
}

/// Only status buttons supply this snapshot. An edit form must never gain
/// permission to complete a whole group by including an unrelated edit.
struct OmniCompletionIntent: Codable, Sendable {
    let state: OmniCatalog.CompletionState
    let descendants: [String: String]
    // Missing revisions mean the source returned null. Never send child
    // titles or local notes to check for concurrent edits.
    let revisions: [String: Int64]
    let priorOccurrences: Int

    init(id: String, catalog: OmniCatalog, state: OmniCatalog.CompletionState) {
        self.state = state
        descendants = catalog.descendantEdges(of: id)
        revisions = Dictionary(uniqueKeysWithValues: descendants.keys.compactMap { child in
            catalog.completionStates?[child]?.modified.map { (child, $0) }
        })
        priorOccurrences = state.repeating ? catalog.taskIDs.filter { TaskLinkPolicy.isOccurrence($0, of: id) }.count : .zero
    }

    func validate(id: String, before: OmniTaskValues, after: OmniTaskValues) throws {
        try state.validate()
        var expected = before
        expected.completed.toggle()
        guard expected == after, !state.past, !state.repeating || after.completed,
              (.zero...PlanPolicy.maxRemote).contains(priorOccurrences),
              descendants.count < PlanPolicy.maxRemote, descendants[id] == nil,
              revisions.count <= descendants.count,
              revisions.keys.allSatisfy({ descendants[$0] != nil }) else { throw PlanPolicy.invalid }
        for child in descendants.keys {
            guard TaskLinkPolicy.validID(child) else { throw PlanPolicy.invalid }
            try OmniCatalog.CompletionState.validateRevision(revisions[child])
            var cursor = child, depth = OmniWritePolicy.one
            while cursor != id {
                guard depth < PlanPolicy.maxDepth, let parent = descendants[cursor] else { throw PlanPolicy.invalid }
                cursor = parent
                depth += OmniWritePolicy.one
            }
        }
    }
}

struct OmniTaskChange: Codable, Sendable {
    let id: String?
    let before: OmniTaskValues?
    let after: OmniTaskValues
    let note: String?
    var completion: OmniCompletionIntent? = nil
    var reschedule: OmniCatalog.CompletionState? = nil
    var rescheduleMode: OmniRescheduleMode? = nil
    var expectedModified: Int64? = nil
    var sop: SOPWriteGuard? = nil
    var execution: ExecutionRoute? = nil
    var reviewCreation: ReviewCreation? = nil
    private static func days(from start: Date, to end: Date) -> Int? {
        let calendar = PlanPolicy.calendar
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: start),
                                       to: calendar.startOfDay(for: end)).day
    }

    var changesRecurrence: Bool { before?.recurrence != after.recurrence }

    func validate() throws {
        try after.validate()
        try sop?.validate(self)
        if let reviewCreation {
            guard id == nil, before == nil, execution != nil else { throw PlanPolicy.invalid }
            try reviewCreation.validate(after)
        }
        if let execution {
            guard execution.source?.id == before?.projectID, execution.destination?.id == after.projectID,
                  !changesRecurrence, after.recurrence == nil, completion == nil, sop == nil,
                  reschedule == nil, note == nil, id == nil || expectedModified != nil else { throw PlanPolicy.invalid }
            if var prior = before, prior.completed {
                prior.completed = false
                guard prior == after else { throw PlanPolicy.invalid }
            }
        }
        if let expectedModified {
            guard id != nil, completion == nil, reschedule == nil, before?.completed == false || execution != nil,
                  before?.recurrence == nil else { throw PlanPolicy.invalid }
            try OmniCatalog.CompletionState(repeating: false, past: false, modified: expectedModified).validate()
        }
        // An existing rule may have no usable anchor on older databases.
        // A status click must not rewrite it or prevent a normal completion.
        if changesRecurrence {
            guard completion == nil, before?.completed != true, !after.completed else {
                throw OmniWritePolicy.activeRule
            }
        }
        if completion == nil, let rule = after.recurrence,
           changesRecurrence || before?.planned != after.planned || before?.due != after.due || after.completed {
            try rule.validate(planned: after.planned, due: after.due, completed: after.completed)
        }
        if let id {
            guard TaskLinkPolicy.validID(id), !TaskLinkPolicy.isOccurrenceID(id),
                  let before, note == nil, before.parentID != id,
                  after.parentID != id else { throw PlanPolicy.invalid }
            try before.validate()
            if let reschedule {
                // Only the selected schedule fields can change. Reject altered clocks,
                // mixed edits and completion intents before starting a script.
                try reschedule.validate()
                let mode = rescheduleMode ?? .planOnly
                guard completion == nil, !reschedule.past, !reschedule.repeating,
                      !before.completed, before.recurrence == nil else { throw PlanPolicy.invalid }
                var expected = before
                switch mode {
                case .planOnly:
                    guard let original = before.planned, let planned = after.planned,
                          !PlanPolicy.calendar.isDate(original, inSameDayAs: planned),
                          try GanttMove.preservingTime(original, on: planned, in: .current) == planned,
                          after.due.map({ planned <= $0 }) ?? true else { throw PlanPolicy.invalid }
                    expected.planned = planned
                case .dueOnly:
                    guard let original = before.due, let due = after.due,
                          !PlanPolicy.calendar.isDate(original, inSameDayAs: due),
                          try GanttMove.preservingTime(original, on: due, in: .current) == due,
                          after.planned.map({ $0 <= due }) ?? true else { throw PlanPolicy.invalid }
                    expected.due = due
                case .shiftBoth:
                    guard let origPlan = before.planned, let newPlan = after.planned,
                          let origDue = before.due, let newDue = after.due,
                          !PlanPolicy.calendar.isDate(origPlan, inSameDayAs: newPlan),
                          try GanttMove.preservingTime(origPlan, on: newPlan, in: .current) == newPlan,
                          try GanttMove.preservingTime(origDue, on: newDue, in: .current) == newDue,
                          Self.days(from: origPlan, to: newPlan) == Self.days(from: origDue, to: newDue),
                          newPlan <= newDue else { throw PlanPolicy.invalid }
                    expected.planned = newPlan
                    expected.due = newDue
                }
                guard expected == after else { throw PlanPolicy.invalid }
            }
            try completion?.validate(id: id, before: before, after: after)
        } else {
            guard before == nil, completion == nil, reschedule == nil else { throw PlanPolicy.invalid }
            if let note {
                try PlanPolicy.check(note, "任务备注", limit: TaskLinkPolicy.maxNote, lines: true)
            }
        }
    }
}

/// Fixed-field replies carry identifiers, codes, flags and counts. None can
/// contain a colon. Count raw members too, since Foundation coalesces duplicate
/// keys. Never apply this check to free text such as the body of a note.
enum OmniReceiptEnvelope {
    private static let separator = UInt8(ascii: ":")

    static func matches(_ bytes: Data, fields: Int) -> Bool {
        bytes.lazy.filter { $0 == separator }.count == fields
    }
}

/// The caller authorizes one change, checks its receipt and refreshes the local
/// snapshot. Never repeat a script automatically, even if the pipe times out.
struct OmniTaskWriter: Sendable {
    typealias Transport = @Sendable (Data) throws -> Data
    private let transport: Transport
    static let uncertain = Problem("无法确认 OmniFocus 任务是否已完整写入。请先刷新并核对，避免重复提交。")

    init() {
        transport = { data in
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) != nil else {
                throw TaskNotCreated("未找到 Mac 版 OmniFocus 4。")
            }
            return try OmniFocusScript.run(data, source: OmniTaskWriteScript.source)
        }
    }

    init(transport: @escaping Transport) { self.transport = transport }

    private enum Failure: String {
        case unavailable, permission, stale, project, parent, tag, repeating, recurrence, group, planned, invalid, partial

        var message: String {
            switch self {
            case .permission: "未取得 OmniFocus 自动化权限，请检查系统设置。"
            case .unavailable: "无法访问 OmniFocus 默认数据库。请检查 OmniFocus 4 Pro 授权。"
            case .stale: "OmniFocus 任务已变化、已放弃或已移除。请刷新后重新编辑。"
            case .project: "目标项目已结束或不存在。请刷新项目后重试。"
            case .parent: "父任务不可用、所属项目不符或嵌套过深。请刷新并重新选择。"
            case .tag: "所选标签不存在或已放弃。请刷新标签后重试。"
            case .repeating: "请用圆圈完成本次重复。历史实例、移动重复任务或嵌套重复请在 OmniFocus 中处理。"
            case .recurrence: "OmniFocus 无法使用这条规则。请检查首次日期，并确认已安装支持重复规则的 OmniFocus 4.7 或更高版本。"
            case .group: "请刷新后在计划中心点圆圈完成父任务。移动任务组请在 OmniFocus 中操作。"
            case .planned: "当前 OmniFocus 数据库不支持计划日期。"
            case .invalid: "任务字段或层级异常，未写入 OmniFocus。"
            case .partial: OmniTaskWriter.uncertain.message
            }
        }
    }

    private enum ReplyKey: String {
        case id, occurrenceID, failure
    }

    func write(_ change: OmniTaskChange) async throws -> TaskReceipt {
        do { try change.validate() } catch { throw TaskNotCreated(error.localizedDescription) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard !Task.isCancelled, let data = try? encoder.encode(change), data.count <= OmniFocusScript.inputLimit else {
            throw TaskNotCreated("任务请求已取消、超出容量或无法编码。")
        }
        let trace = UUID().uuidString
        let log = OmniFocusScript.log
        log.info("Task write started \(trace, privacy: .public), create \(change.id == nil, privacy: .public), recurrence changed \(change.changesRecurrence, privacy: .public)")
        do {
            let output = try await OmniAutomation.perform(.taskWrite) { try transport(data) }
            // Only the exact failure envelope proves nothing was submitted.
            // Decoding an optional-field struct would silently ignore an
            // unknown receipt key or treat a null identifier as absent.
            guard output.count <= OmniFocusScript.outputLimit,
                  let reply = try? JSONDecoder().decode([String: String].self, from: output),
                  OmniReceiptEnvelope.matches(output, fields: reply.count),
                  reply.keys.allSatisfy({ ReplyKey(rawValue: $0) != nil }) else { throw Self.uncertain }
            if let code = reply[ReplyKey.failure.rawValue] {
                guard reply.count == OmniWritePolicy.one, let failure = Failure(rawValue: code),
                      failure != .partial else { throw Self.uncertain }
                log.warning("Task write rejected \(trace, privacy: .public), reason \(failure.rawValue, privacy: .public)")
                throw TaskNotCreated(failure.message)
            }
            guard let id = reply[ReplyKey.id.rawValue], TaskLinkPolicy.validID(id), !TaskLinkPolicy.isOccurrenceID(id),
                  change.id == nil || change.id == id else {
                throw Self.uncertain
            }
            let occurrenceID = reply[ReplyKey.occurrenceID.rawValue]
            if let occurrence = occurrenceID {
                guard change.completion?.state.repeating == true, change.after.completed,
                      TaskLinkPolicy.isOccurrence(occurrence, of: id) else { throw Self.uncertain }
            }
            log.info("Task write confirmed \(trace, privacy: .public)")
            return TaskReceipt(id: occurrenceID ?? id)
        } catch let rejection as TaskNotCreated {
            throw rejection
        } catch {
            log.error("Task write outcome uncertain \(trace, privacy: .public)")
            throw Self.uncertain
        }
    }
}
