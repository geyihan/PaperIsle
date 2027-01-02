import Foundation
import IsleCore
import IslePlanning
import OSLog

/// A single write-ahead intent covers the entire local plan swap. It contains
/// opaque identities and routing metadata only, never titles or document text.
struct GoalPendingTaskLinks: Codable, Equatable {
    struct Row: Codable, Equatable {
        let taskID: UUID
        let occurrence: UUID
        let origin: GoalSourceOrigin
        let week: Int?
        let source: EntryKey?
        let line: Int?
        let isNew: Bool

        init(_ item: PlanItem, week: Int?, source: EntryKey? = nil, line: Int? = nil, isNew: Bool) {
            taskID = item.id
            occurrence = item.reviewIdentity
            origin = GoalStore.sourceOrigin(for: item.origin)
            self.week = week
            self.source = source ?? item.key
            self.line = line
            self.isNew = isNew
        }

        func matches(_ item: PlanItem) -> Bool {
            taskID == item.id && occurrence == item.reviewIdentity &&
                origin == GoalStore.sourceOrigin(for: item.origin) && !item.missing
        }
    }

    let id: UUID
    let goalID: UUID
    let cycleID: UUID
    let isOutline: Bool
    var rows: [Row]
    var isFolderBatch: Bool? = nil

    func validate() throws {
        let folder = isFolderBatch == true
        guard !rows.isEmpty, rows.count <= GoalCyclePolicy.maxOutlineItems,
              Set(rows.map(\.taskID)).count == rows.count,
              Set(rows.map(\.occurrence)).count == rows.count,
              isOutline || rows.count == 1,
              !folder || isOutline else { throw GoalTaskLinkJournal.invalid }
        for row in rows {
            if folder {
                guard row.isNew, row.origin == .local, row.source == nil, row.line == nil,
                      row.week.map({ GoalCyclePolicy.executionWeeksRange.contains($0) }) ?? false
                else { throw GoalTaskLinkJournal.invalid }
            } else {
                guard !row.isNew || row.origin == .local,
                      isOutline == (row.line != nil),
                      !isOutline || row.source != nil,
                      row.line.map({ $0 > .zero }) ?? true,
                      row.week.map({ GoalCyclePolicy.executionWeeksRange.contains($0) }) ?? true
                else { throw GoalTaskLinkJournal.invalid }
            }
        }
    }

    func receipt(message: String? = nil) -> GoalMultiStepReceipt {
        GoalMultiStepReceipt(
            id: id, operationID: id, kind: isOutline ? .outlineBatchCreateAndLink : .taskCreateAndLink,
            primaryArtifactStatus: .succeeded, linkArtifactStatus: message == nil ? .succeeded : .failedRetryable,
            createdTaskIDs: rows.map(\.taskID), savedNoteKey: nil, savedNoteTitle: nil,
            weekPlanConfirmedAt: nil, goalCommitmentCount: .zero, errorMessage: message
        )
    }
}

struct GoalTaskLinkJournal {
    private enum Settings: LocalArchivePolicy {
        static let file = "goal-task-links.pending.json"
        static let maxBytes = Policy.mebibyte
        static let requiresPrivateMode = true
        static let unavailable = Problem("无法核对待恢复的目标关联，请检查本机资料目录。")
        static let stale = Problem("待补全的目标关联已变化，请刷新后核对。")
    }
    private typealias File = LocalArchiveFile<Settings>
    private struct Envelope: Codable {
        static let current = 1
        var schema = Envelope.current
        var pending: GoalPendingTaskLinks?
    }

    static let invalid = Problem("目标关联恢复记录无效，已保留原文件。")
    static let occupied = Problem("已有待补全的任务关联，请到对应目标完成或放弃关联。")
    static let retry = "原任务已保存，目标关联未完成。请只重试关联，勿重复创建任务。"
    let home: URL

    private func decode(_ bytes: Data?) throws -> GoalPendingTaskLinks? {
        guard let bytes else { return nil }
        let state = try JSONDecoder().decode(Envelope.self, from: bytes)
        guard state.schema == Envelope.current else { throw Self.invalid }
        try state.pending?.validate()
        return state.pending
    }

    func read() throws -> GoalPendingTaskLinks? {
        try decode(File(home: home).read())
    }

    /// The caller may already own the home lock. Verification must be read-only.
    func check(_ pending: GoalPendingTaskLinks) throws {
        guard try read() == pending else { throw Settings.stale }
    }

    private func update(_ transform: (GoalPendingTaskLinks?) throws -> GoalPendingTaskLinks?) throws {
        let file = try File(home: home)
        try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            let bytes = try file.read()
            let current = try decode(bytes)
            let next = try transform(current)
            guard next != current else { return }
            try next?.validate()
            let data = try JSONEncoder().encode(Envelope(pending: next))
            guard data.count <= Settings.maxBytes else { throw Self.invalid }
            try file.replaceLocked(data, replacing: bytes)
        }
    }

    func reserve(_ pending: GoalPendingTaskLinks) throws {
        try update { current in
            guard current == nil else { throw Self.occupied }
            return pending
        }
        GoalArchivePolicy.log.info("Goal association prepared op=\(pending.id.uuidString, privacy: .public), count=\(pending.rows.count, privacy: .public)")
    }

    func finish(_ pending: GoalPendingTaskLinks, checking check: () throws -> Void = {}) throws {
        try update { current in
            try check()
            guard current == pending else { throw Settings.stale }
            return nil
        }
    }

    func clearRemote(checking check: () throws -> Void = {}) throws {
        try update { current in
            try check()
            guard var current else { return nil }
            current.rows.removeAll { $0.origin == .omniFocus }
            return current.rows.isEmpty ? nil : current
        }
    }
}
