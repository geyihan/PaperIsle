import Darwin
import Foundation
import IsleCore
import IsleStorage
import OSLog

/// An old (task, occurrence) pair can disappear even though each ID still
/// exists on a different row. Neither ID alone authorizes reattaching a jot.
struct FocusJotRecovery: Sendable {
    typealias Row = FocusJotStore.RecoveryRow
    private typealias File = LocalArchiveFile<FocusJotPolicy>
    private enum Limits {
        static let maxEntries = PlanPolicy.maxItems * 4
        static let maxCandidates = PlanPolicy.maxItems
        static let tooMany = Problem("本机目录中的记录过多，已停止检查，原文件保持不变。")
        static let copyFailed = Problem("无法复制文字，原稿保持不变。")
    }

    let rows: [Row]
    let unreadable: Int
    let version: UUID
    private let home: URL

    // Completed or cancelled tasks may no longer have a focus entry point.
    // A historical copy is still a different owner from its source occurrence.
    private static func excluded(_ item: PlanItem, catalog: OmniCatalog?) -> Bool {
        guard !item.missing else { return false }
        switch item.status {
        case .todo, .doing: return true
        case .done, .cancelled:
            guard let id = item.remoteID else { return false }
            return !ExistingTaskLink.isCurrent(id, catalog: catalog)
        }
    }

    @MainActor static func list(in model: Workspace, maxCandidates: Int = Limits.maxCandidates) async throws -> Self {
        let plans = model.plans, home = model.files.home, version = plans.generation
        guard plans.issue == nil, plans.reportHome == home, plans.items.count <= PlanPolicy.maxItems,
              maxCandidates > .zero, maxCandidates <= Limits.maxCandidates
        else { throw FocusJotPolicy.unavailable }
        let items = plans.items, catalog = plans.catalog, sessionID = model.focusSession?.id
        let active = model.focusSession.map {
            FocusJotStore(home: home, taskID: $0.taskID, reviewIdentity: $0.reviewIdentity)
        }
        let verifyPlan = plans.reviewRevisionCheck()
        let result = try await MaterialReviewPage.background {
            try verifyPlan()
            var live = Set<UUID>()
            if let active { live.insert(active.recordID) }
            for item in items where excluded(item, catalog: catalog) {
                try Task.checkCancellation()
                live.insert(FocusJotStore(home: home, taskID: item.id, reviewIdentity: item.reviewIdentity).recordID)
            }
            let result = try scan(home: home, excluding: live, version: version, maxCandidates: maxCandidates)
            try verifyPlan()
            return result
        }
        guard plans.issue == nil, plans.generation == version, model.focusSession?.id == sessionID
        else { throw FocusJotPolicy.stale }
        return result
    }

    private static func scan(home: URL, excluding live: Set<UUID>, version: UUID, maxCandidates: Int) throws -> Self {
        let directory = try BackupDestination.openDirectory(home)
        guard let stream = fdopendir(directory) else {
            close(directory)
            throw FocusJotPolicy.unavailable
        }
        defer { closedir(stream) }
        _ = try File(home: home, matchingLockedDirectory: directory)
        var visited = Int.zero, unreadable = Int.zero, seen = Set<UUID>(), rows = [Row]()
        while true {
            try Task.checkCancellation()
            errno = .zero
            guard let entry = readdir(stream) else {
                guard errno == .zero else { throw FocusJotPolicy.unavailable }
                break
            }
            visited += 1
            guard visited <= Limits.maxEntries else { throw Limits.tooMany }
            var info = entry.pointee
            let length = Int(info.d_namlen)
            guard length > .zero, length < MemoryLayout.size(ofValue: info.d_name),
                  let name = withUnsafeBytes(of: &info.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  name.hasSuffix(FocusJotPolicy.file),
                  let id = UUID(uuidString: String(name.dropLast(FocusJotPolicy.file.count))),
                  name.utf8.elementsEqual((id.uuidString + FocusJotPolicy.file).utf8),
                  !live.contains(id), seen.insert(id).inserted else { continue }
            do {
                if let row = try Row(home: home, recordID: id) { rows.append(row) }
            } catch {
                unreadable += 1
            }
            // The directory traversal limit also bounds tombstones and damaged
            // files. Only a verified draft consumes a place in the result.
            guard rows.count <= maxCandidates else { throw Limits.tooMany }
        }
        _ = try File(home: home, matchingLockedDirectory: directory)
        PlanArchivePolicy.log.info("Checked local focus jot recovery candidates, skipped \(unreadable, privacy: .public)")
        return Self(rows: rows.sorted { $0.id.uuidString < $1.id.uuidString }, unreadable: unreadable,
                    version: version, home: home)
    }

    @MainActor private func checked(_ row: Row, in model: Workspace) throws -> FocusJotStore.Snapshot {
        let store = row.store
        guard home == model.files.home, home == model.plans.reportHome, store.home == home,
              rows.contains(row), !model.plans.items.contains(where: {
                  $0.id == store.taskID && $0.reviewIdentity == store.reviewIdentity &&
                      Self.excluded($0, catalog: model.plans.catalog)
              }) else { throw FocusJotPolicy.stale }
        if let session = model.focusSession,
           session.taskID == store.taskID, session.reviewIdentity == store.reviewIdentity {
            throw FocusJotPolicy.stale
        }
        try model.plans.checkRevision(version)
        return try row.snapshot()
    }

    @MainActor func read(_ row: Row, in model: Workspace) throws -> String {
        try checked(row, in: model).text
    }

    @MainActor func copy(_ row: Row, in model: Workspace, write: (String) -> Bool) throws {
        let text = try read(row, in: model)
        guard !text.isEmpty, write(text) else { throw Limits.copyFailed }
    }

    @MainActor func discard(_ row: Row, in model: Workspace) throws {
        let snapshot = try checked(row, in: model)
        // Recheck the plan under the same home lock as the exact-byte CAS.
        try row.store.discard(snapshot, verify: model.plans.reviewRevisionCheck())
    }
}
