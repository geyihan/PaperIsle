import Foundation
import IsleCore
import IslePlanning
import OSLog

extension GoalDocumentRef {
    init(_ key: EntryKey) {
        self.init(library: key.library, document: key.document)
    }

    var entryKey: EntryKey {
        EntryKey(library: library, document: document)
    }
}

/// Private, versioned local archive for native goal management (`goals.json`).
/// Never touches `plans.json` schema and never creates a file during read-only
/// inspection or when goals are unused (A01).
enum GoalArchivePolicy: LocalArchivePolicy {
    static let file = GoalCyclePolicy.file
    static let maxBytes = GoalCyclePolicy.maxArchiveBytes
    static let requiresPrivateMode = true
    static let unavailable = GoalCyclePolicy.archiveUnavailable
    static let stale = GoalCyclePolicy.archiveStale
    static let log = Logger(subsystem: Policy.subsystem, category: "goals")
}

enum GoalArchiveUpgradeBackupPolicy: LocalArchivePolicy {
    static let file = GoalCyclePolicy.upgradeBackupFile
    static let maxBytes = GoalCyclePolicy.maxArchiveBytes
    static let requiresPrivateMode = true
    static let unavailable = GoalCyclePolicy.backupFailed
    static let stale = GoalCyclePolicy.backupFailed
}

/// Multi-step cross-file receipt so partial failures (e.g. task created or note
/// saved, then goal archive link write failed) can safely retry ONLY the missing
/// link step without creating duplicate tasks or notes (A10 / C09 / Section 14).
struct GoalMultiStepReceipt: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case taskCreateAndLink
        case outlineBatchCreateAndLink
        case reviewNoteExportAndLink
        case weekDualConfirmation
    }

    enum StepStatus: String, Sendable {
        case succeeded
        case failedRetryable
        case pending
        case notSelected
    }

    let id: UUID
    let operationID: UUID
    let kind: Kind
    let primaryArtifactStatus: StepStatus
    let linkArtifactStatus: StepStatus
    let createdTaskIDs: [UUID]
    let savedNoteKey: EntryKey?
    let savedNoteTitle: String?
    let weekPlanConfirmedAt: Date?
    let goalCommitmentCount: Int
    let errorMessage: String?

    var needsLinkRetry: Bool {
        primaryArtifactStatus == .succeeded && linkArtifactStatus == .failedRetryable
    }
}

/// Immutable snapshot of the on-disk `goals.json` archive pinned to its directory
/// identity and raw bytes for compare-and-swap publishing.
struct GoalArchive: Sendable {
    private typealias File = LocalArchiveFile<GoalArchivePolicy>
    private typealias BackupFile = LocalArchiveFile<GoalArchiveUpgradeBackupPolicy>

    struct Snapshot: Sendable {
        let document: GoalArchiveDocument
        let isEmpty: Bool
        fileprivate let bytes: Data?
        fileprivate let directory: LocalArchiveFile<GoalArchivePolicy>.DirectoryID

        var revisionID: UUID { document.revisionID }
    }

    enum UpgradeBackupResult: Equatable, Sendable {
        case notNeeded
        case verified(bytesCount: Int)
    }

    let home: URL

    init(home: URL) {
        self.home = home
    }

    /// Reads `goals.json` without creating the file or directory when absent (A01).
    func read() throws -> Snapshot {
        let file = try File(home: home)
        return try read(from: file)
    }

    private func read(from file: File) throws -> Snapshot {
        let directory = try file.directoryID()
        guard let bytes = try file.read() else {
            return Snapshot(document: GoalArchiveDocument(), isEmpty: true, bytes: nil, directory: directory)
        }
        guard bytes.count <= GoalArchivePolicy.maxBytes else {
            GoalArchivePolicy.log.error("Goal archive rejected: oversized bytes=\(bytes.count, privacy: .public)")
            throw GoalArchivePolicy.unavailable
        }
        do {
            // Pre-check schema version before full decode so future versions
            // return a clear unsupportedSchema error rather than generic corruption.
            struct Header: Decodable { let schema: Int }
            let header = try JSONDecoder().decode(Header.self, from: bytes)
            if header.schema > GoalCyclePolicy.schema {
                GoalArchivePolicy.log.warning("Goal archive rejected: newer schema=\(header.schema, privacy: .public)")
                throw GoalCyclePolicy.unsupportedSchema
            }
            let doc = try JSONDecoder().decode(GoalArchiveDocument.self, from: bytes)
            try doc.validate()
            return Snapshot(document: doc, isEmpty: false, bytes: bytes, directory: directory)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            GoalArchivePolicy.log.error("Goal archive decode/validation failed")
            throw GoalArchivePolicy.unavailable
        }
    }

    /// Verifies that the archive directory and bytes on disk still match `snapshot`.
    func check(_ snapshot: Snapshot) throws {
        let file = try File(home: home)
        guard try file.directoryID() == snapshot.directory,
              try file.read() == snapshot.bytes else {
            throw GoalArchivePolicy.stale
        }
    }

    /// Atomically publishes an updated `GoalArchiveDocument` using the workspace
    /// directory lock (`flock`) and compare-and-swap byte verification.
    /// Rejects stale concurrent windows (D01) and replaced directories (D03).
    @discardableResult
    func publish(
        _ nextDocument: GoalArchiveDocument,
        expectedRevision: UUID,
        operationID: UUID,
        previous: Snapshot,
        beforeRename: (() throws -> Void)? = nil
    ) throws -> Snapshot {
        try Task.checkCancellation()
        var candidate = nextDocument
        candidate.schema = GoalCyclePolicy.schema
        candidate.lastOperationID = operationID
        if candidate.revisionID == expectedRevision {
            candidate.revisionID = UUID()
        }
        try candidate.validate()
        let encoded = try JSONEncoder().encode(candidate)
        guard encoded.count <= GoalArchivePolicy.maxBytes else {
            throw GoalCyclePolicy.ValidationError(field: "目标归档", message: "目标归档体积超过上限（\(GoalArchivePolicy.maxBytes / Policy.mebibyte) MiB），已保留原文件。")
        }

        let file = try File(home: home)
        return try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            let current = try read(from: file)
            // Optimistic concurrency guard across two windows (D01).
            guard current.directory == previous.directory,
                  current.bytes == previous.bytes,
                  (previous.isEmpty && current.isEmpty) || current.document.revisionID == expectedRevision else {
                GoalArchivePolicy.log.notice("Goal archive publish rejected: stale revision, op=\(operationID.uuidString, privacy: .public)")
                throw GoalArchivePolicy.stale
            }
            // Idempotency guard if the exact operation already committed.
            if current.document.lastOperationID == operationID {
                return current
            }
            try file.replaceLocked(encoded, replacing: previous.bytes, validateBeforeRename: beforeRename)
            let updatedDir = try file.directoryID()
            GoalArchivePolicy.log.info(
                "Goal archive saved, op=\(operationID.uuidString, privacy: .public), cycles=\(candidate.cycles.count, privacy: .public), goals=\(candidate.goals.count, privacy: .public), bytes=\(encoded.count, privacy: .public)"
            )
            return Snapshot(document: candidate, isEmpty: false, bytes: encoded, directory: updatedDir)
        }
    }

    /// Generates and byte-verifies a pre-upgrade backup before any schema upgrade.
    /// If backup creation or verification fails, upgrade MUST halt with original intact (D04).
    func createVerifiedUpgradeBackup(
        checking snapshot: Snapshot,
        injectFailure: (() throws -> Void)? = nil
    ) throws -> UpgradeBackupResult {
        guard let rawBytes = snapshot.bytes, !rawBytes.isEmpty else { return .notNeeded }
        let file = try File(home: home)
        return try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            guard try file.directoryID() == snapshot.directory,
                  try file.read() == rawBytes else {
                throw GoalArchivePolicy.stale
            }
            if let injectFailure {
                try injectFailure()
            }
            let backup = try file.siblingLocked(GoalArchiveUpgradeBackupPolicy.self, home: home)
            let existingBackup = try backup.read()
            if existingBackup != rawBytes {
                try backup.replaceLocked(rawBytes, replacing: existingBackup)
            }
            // Read back and verify exact byte identity before permitting any upgrade.
            guard let verified = try backup.read(), verified == rawBytes else {
                GoalArchivePolicy.log.error("Goal upgrade backup verification failed; halting upgrade")
                throw GoalCyclePolicy.backupFailed
            }
            return .verified(bytesCount: verified.count)
        }
    }

    /// Cleans OmniFocus external evidence, remote links, and remote commitment/settlement
    /// references when the user actively clears the local OmniFocus copy (D07).
    /// Preserves local records, user notes, and independent Markdown notes while marking scope shift.
    func clearRemote(checking verify: () throws -> Void) throws {
        let file = try File(home: home)
        try file.exclusively(busy: GoalCyclePolicy.archiveBusy) {
            try verify()
            let current = try read(from: file)
            guard !current.isEmpty else { return }
            var next = current.document
            var touchedCycles = Set<UUID>()
            var changed = false

            // 1. Remove OmniFocus-sourced observations/evidence; keep local & markdown evidence.
            let affectedGoals = Set(next.observations.lazy.filter { $0.sourceOrigin == .omniFocus }.map(\.goalID))
            let origObsCount = next.observations.count
            for obs in next.observations where obs.sourceOrigin == .omniFocus {
                touchedCycles.insert(obs.cycleID)
            }
            next.observations.removeAll { $0.sourceOrigin == .omniFocus }
            if next.observations.count != origObsCount { changed = true }

            // 2. Remove OmniFocus task links; keep local & markdown links.
            let origLinkCount = next.links.count
            for link in next.links where link.origin == .omniFocus {
                touchedCycles.insert(link.cycleID)
            }
            next.links.removeAll { $0.origin == .omniFocus }
            if next.links.count != origLinkCount { changed = true }

            // 3. Remove OmniFocus project references from goals (keep local_ projects).
            for idx in next.goals.indices {
                // Adjustment snapshots can contain totals from deleted observations.
                // Preserve the user's criteria and reasons without keeping inferred results.
                if affectedGoals.contains(next.goals[idx].id) {
                    next.goals[idx].revisions = next.goals[idx].revisions.map { revision in
                        GoalRevision(id: revision.id, version: revision.version, changedAt: revision.changedAt,
                                     reason: revision.reason, previousMetric: revision.previousMetric,
                                     newMetric: revision.newMetric,
                                     previousAcceptanceCriteria: revision.previousAcceptanceCriteria,
                                     newAcceptanceCriteria: revision.newAcceptanceCriteria,
                                     observedSummaryAtChange: GoalCyclePolicy.restrictedSummaryNotice,
                                     unitIncompatible: revision.unitIncompatible)
                    }
                }
                let before = next.goals[idx].linkedProjectIDs
                let filtered = before.filter { $0.hasPrefix(PlanPolicy.localPrefix) }
                if filtered != before {
                    next.goals[idx].linkedProjectIDs = filtered
                    touchedCycles.insert(next.goals[idx].cycleID)
                    changed = true
                }
            }

            // 4. Remove OmniFocus commitments and OmniFocus stage deliveries; keep local/markdown.
            let externalIDs = Set(next.commitments.filter { $0.origin == .omniFocus }.map(\.id))
            var mixedEvidence = Set<UUID>()
            let origCommitCount = next.commitments.count
            for commit in next.commitments where commit.origin == .omniFocus {
                touchedCycles.insert(commit.cycleID)
            }
            next.commitments.removeAll { $0.origin == .omniFocus }
            if next.commitments.count != origCommitCount { changed = true }
            for idx in next.commitments.indices {
                if let replacement = next.commitments[idx].replacedByCommitmentID, externalIDs.contains(replacement) {
                    next.commitments[idx].replacedByCommitmentID = nil
                }
                let beforeDel = next.commitments[idx].stageDeliveries.count
                next.commitments[idx].stageDeliveries.removeAll { $0.sourceOrigin == .omniFocus }
                if next.commitments[idx].stageDeliveries.count != beforeDel {
                    mixedEvidence.insert(next.commitments[idx].id)
                    touchedCycles.insert(next.commitments[idx].cycleID)
                    changed = true
                }
            }

            // 5. Remove OmniFocus settlement records, mark affected weeks with clearedRemoteEvidence = true.
            for idx in next.settlements.indices {
                let before = next.settlements[idx].records.count
                next.settlements[idx].records.removeAll { $0.origin == .omniFocus }
                // A local commitment may have been credited using external stage
                // evidence. Its denominator stays, but the old proof and score do not.
                var reset = false
                for row in next.settlements[idx].records.indices
                    where mixedEvidence.contains(next.settlements[idx].records[row].commitmentID) {
                    next.settlements[idx].records[row].evidenceNote = ""
                    next.settlements[idx].records[row].occurredAt = nil
                    next.settlements[idx].records[row].actualCount = nil
                    next.settlements[idx].records[row].verdict = .unknown
                    reset = true
                }
                next.settlements[idx].revisions.removeAll {
                    externalIDs.contains($0.commitmentID) || mixedEvidence.contains($0.commitmentID)
                }
                if reset || next.settlements[idx].records.count != before {
                    next.settlements[idx].clearedRemoteEvidence = true
                    touchedCycles.insert(next.settlements[idx].cycleID)
                    changed = true
                }
            }

            // 6. Mark affected cycles so UI explicitly explains scope shift without fabricating old evidence.
            for idx in next.cycles.indices where touchedCycles.contains(next.cycles[idx].id) {
                next.cycles[idx].clearedRemoteEvidence = true
            }

            guard changed else { return }
            next.revisionID = UUID()
            next.lastOperationID = UUID()
            try next.validate()
            let bytes = try JSONEncoder().encode(next)
            try verify()
            try file.replaceLocked(bytes, replacing: current.bytes)
            GoalArchivePolicy.log.info(
                "Cleared remote evidence from goal archive, cyclesAffected=\(touchedCycles.count, privacy: .public)"
            )
        }
    }
}
