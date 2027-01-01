import Foundation
import IsleCore
import IslePlanning
import OSLog

extension GoalStore {
    /// Editable fields never replace lifecycle data, task decisions or a previously attached note.
    func saveCycleReview(_ record: GoalCycleReviewRecord, expectedRevision: UUID? = nil) throws {
        try record.validate()
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard doc.cycles.contains(where: { $0.id == record.cycleID }) else {
                throw GoalArchivePolicy.stale
            }
            var copy = record
            copy.updatedAt = now
            if let idx = doc.reviews.firstIndex(where: { $0.cycleID == record.cycleID }) {
                let prior = doc.reviews[idx]
                guard prior.version == record.version, prior.version < Int.max else {
                    throw GoalArchivePolicy.stale
                }
                copy.archivedAt = prior.archivedAt
                copy.exportedNoteKey = prior.exportedNoteKey
                copy.exportedNoteTitle = prior.exportedNoteTitle
                if copy.carryoverDecisions.isEmpty { copy.carryoverDecisions = prior.carryoverDecisions }
                copy.version = prior.version + 1
                doc.reviews[idx] = copy
            } else {
                doc.reviews.append(copy)
            }
        }
    }

    /// Persist the exact preview inputs and its successful note link together. A retry can
    /// attach an existing note but cannot replace a newer form or a different note.
    func attachExportedReviewNote(
        cycleID: UUID, noteKey: EntryKey, noteTitle: String,
        expectedRevision: UUID? = nil, options: GoalReviewPreviewOptions? = nil
    ) throws {
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard doc.cycles.contains(where: { $0.id == cycleID }) else { throw GoalArchivePolicy.stale }
            let idx = doc.reviews.firstIndex { $0.cycleID == cycleID }
            var review = idx.map { doc.reviews[$0] } ?? GoalCycleReviewRecord(cycleID: cycleID)
            guard review.exportedNoteKey == nil || review.exportedNoteKey == GoalDocumentRef(noteKey),
                  review.version < Int.max else { throw GoalArchivePolicy.stale }
            options?.apply(to: &review)
            review.exportedNoteKey = GoalDocumentRef(noteKey)
            review.exportedNoteTitle = noteTitle
            review.updatedAt = now
            if let idx {
                review.version += 1
                doc.reviews[idx] = review
            } else {
                doc.reviews.append(review)
            }
        }
    }
}

/// One private, recoverable intent per cycle. The generated Markdown, task titles, paths
/// and evidence are never copied here. Prepare before writing the ordinary document.
struct GoalReviewDelivery: Codable, Equatable, Sendable {
    let cycleID: UUID
    let operationID: UUID
    let key: EntryKey
    let reviewVersion: Int?
    let options: GoalReviewPreviewOptions

    private enum Policy: LocalArchivePolicy {
        static let file = ".goal-review-export.json"
        static let maxBytes = IsleCore.Policy.mebibyte
        static let requiresPrivateMode = true
        static let unavailable = Problem("无法核对复盘笔记保存记录，已停止重复创建。")
        static let stale = GoalArchivePolicy.stale
        static let schema = 1
    }

    private struct State: Codable {
        let schema: Int
        let pending: GoalReviewDelivery?
    }

    private typealias File = LocalArchiveFile<Policy>

    private static func decode(_ bytes: Data?, for cycleID: UUID) throws -> Self? {
        guard let bytes else { return nil }
        let state = try JSONDecoder().decode(State.self, from: bytes)
        guard state.schema == Policy.schema else { throw Policy.unavailable }
        if let pending = state.pending {
            guard pending.cycleID == cycleID, (pending.reviewVersion ?? 1) > 0 else { throw Policy.unavailable }
            try pending.options.validate()
        }
        return state.pending
    }

    static func read(cycleID: UUID, home: URL) throws -> Self? {
        try decode(File(home: home, record: cycleID).read(), for: cycleID)
    }

    func reserve(home: URL, checking verify: () throws -> Void) throws {
        let file = try File(home: home, record: cycleID)
        try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            let bytes = try file.read()
            guard try Self.decode(bytes, for: cycleID) == nil else { throw GoalReviewExportError.pendingDelivery }
            try options.validate()
            try verify()
            let state = State(schema: Policy.schema, pending: self)
            try file.replaceLocked(JSONEncoder().encode(state), replacing: bytes)
        }
    }

    func finish(home: URL) throws {
        let file = try File(home: home, record: cycleID)
        try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            let bytes = try file.read()
            guard try Self.decode(bytes, for: cycleID) == self else { throw Policy.stale }
            let state = State(schema: Policy.schema, pending: nil)
            try file.replaceLocked(JSONEncoder().encode(state), replacing: bytes)
        }
    }

    func receipt(title: String, linked: Bool) -> GoalMultiStepReceipt {
        GoalMultiStepReceipt(
            id: operationID, operationID: operationID, kind: .reviewNoteExportAndLink,
            primaryArtifactStatus: .succeeded, linkArtifactStatus: linked ? .succeeded : .failedRetryable,
            createdTaskIDs: [], savedNoteKey: key, savedNoteTitle: title, weekPlanConfirmedAt: nil,
            goalCommitmentCount: 0, errorMessage: linked ? nil : "复盘笔记已写入，关联未完成。请仅重试关联。"
        )
    }

    @MainActor
    func attach(to store: GoalStore, title: String) throws -> GoalMultiStepReceipt {
        guard try Self.read(cycleID: cycleID, home: store.home) == self else { throw Policy.stale }
        let current = store.reviewRecord(for: cycleID)
        if current?.exportedNoteKey != GoalDocumentRef(key) {
            try store.attachExportedReviewNote(
                cycleID: cycleID, noteKey: key, noteTitle: title,
                expectedRevision: store.generation,
                options: current?.version == reviewVersion ? options : nil
            )
        }
        // The note link is durable. A stale marker can be reconciled on the next read.
        do { try finish(home: store.home) } catch {
            GoalArchivePolicy.log.notice("Review link committed with pending cleanup, op=\(operationID.uuidString, privacy: .public)")
        }
        return receipt(title: title, linked: true)
    }
}
