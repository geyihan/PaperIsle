import CryptoKit
import Foundation
import IsleCore
import OSLog

/// The recovery file cannot be used as a command. It contains no names,
/// Markdown, paths or credentials. Each step needs a new live preview.
struct SOPRun: Codable, Equatable, Sendable {
    struct Step: Codable, Equatable, Sendable {
        let position: Int
        let parent: Int?
    }
    struct Pending: Codable, Equatable, Sendable {
        let token: UUID
        let reservedAt: Date
        let version: UUID
        var receipt: String?
    }

    let id: UUID
    let key: EntryKey
    let digest: Data
    let project: String
    let steps: [Step]
    fileprivate(set) var confirmed: [String] = []
    fileprivate(set) var instances: [UUID] = []
    fileprivate(set) var pending: Pending?

    var complete: Bool { confirmed.count == steps.count }
    var next: Step? { steps.indices.contains(confirmed.count) ? steps[confirmed.count] : nil }

    private static func fingerprint(_ preview: SOPPreview, project: String) throws -> Data {
        // Also bind the original mount and access mode. Reopening the same
        // document in a different location cannot silently redirect a run.
        let source = preview.source
        guard let facet = preview.projects.options.first(where: { $0.id == project }) else {
            throw SOPJournal.Policy.stale
        }
        let folders = preview.projects.folders(of: project)
        let parts = [source.mount.path, source.mount.mode.rawValue, source.body, project,
                     preview.customer?.folderID ?? "", preview.customer?.projectID ?? "",
                     preview.customer?.sources.rawValue ?? "", String(folders.count)] + folders + facet.path
        var hash = SHA256()
        for part in parts {
            var size = UInt64(part.utf8.count).bigEndian
            withUnsafeBytes(of: &size) { hash.update(data: Data($0)) }
            hash.update(data: Data(part.utf8))
        }
        return Data(hash.finalize())
    }

    init(preview: SOPPreview, project: String, selection: Set<Int>) throws {
        let nodes = try preview.selected(projectIDs: [project], nodes: selection)
        self.id = UUID()
        self.key = preview.source.key
        self.digest = try Self.fingerprint(preview, project: project)
        self.project = project
        self.steps = nodes.map { Step(position: $0.id, parent: $0.parentID) }
        try validate()
    }

    static func validID(_ value: String) -> Bool {
        TaskLinkPolicy.validID(value) && !TaskLinkPolicy.isOccurrenceID(value)
    }

    func validate() throws {
        guard digest.count == SHA256.byteCount, Self.validID(project),
              !steps.isEmpty, steps.count <= SOPOutline.Policy.limit,
              instances.count == confirmed.count, Set(instances).count == instances.count,
              confirmed.count <= steps.count, !complete || pending == nil else {
            throw SOPJournal.Policy.unavailable
        }
        var known = Set<Int>()
        var previous: Int?
        for step in steps {
            guard (.zero..<Policy.maxRecord).contains(step.position),
                  previous.map({ $0 < step.position }) ?? true,
                  step.parent.map(known.contains) ?? true else { throw SOPJournal.Policy.unavailable }
            previous = step.position
            known.insert(step.position)
        }
        try PlanPolicy.validateDate(pending?.reservedAt)
        let receipts = confirmed + [pending?.receipt].compactMap { $0 }
        guard receipts.allSatisfy(Self.validID), Set(receipts).count == receipts.count else {
            throw SOPJournal.Policy.unavailable
        }
    }

    func nodes(in preview: SOPPreview) throws -> [SOPOutline.Node] {
        try validate()
        guard preview.source.key == key, try Self.fingerprint(preview, project: project) == digest,
              preview.projects.labels[project] != nil else { throw SOPJournal.Policy.stale }
        let ids = Set(steps.map(\.position))
        let subset = preview.outline.nodes.filter { ids.contains($0.id) }
        let parents = Set(steps.compactMap(\.parent))
        guard subset.map({ Step(position: $0.id, parent: $0.parentID) }) == steps,
              subset.allSatisfy({ $0.kind == .step || parents.contains($0.id) }) else {
            throw SOPJournal.Policy.stale
        }
        return subset
    }
}

struct SOPJournal: Sendable {
    enum Policy: LocalArchivePolicy {
        static let file = "sop-operation.json"
        static let schema = 1
        static let maxBytes = 128 * 1024
        static let unavailable = Problem("项目树恢复记录不可用，已停止写入并保留原文件。")
        static let stale = Problem("来源、目标或恢复记录已变化，请重新核对。")
        static let unresolved = Problem("存在尚未核对的创建结果，禁止重复提交。")
    }

    private typealias File = LocalArchiveFile<Policy>
    private enum Phase: String, Codable {
        case ready, reserved, received, complete, closed
        init(_ run: SOPRun?) {
            guard let run else { self = .closed; return }
            if let pending = run.pending {
                self = pending.receipt == nil ? .reserved : .received
            } else {
                self = run.complete ? .complete : .ready
            }
        }
    }

    private struct Archive: Codable {
        let phase: Phase
        let schema: Int
        let revision: UUID
        let run: SOPRun?
    }
    struct Snapshot: Sendable, Equatable {
        let run: SOPRun?
        fileprivate let baseline: Data?
    }
    let home: URL

    func read() throws -> Snapshot {
        do {
            guard let data = try File(home: home).read() else { return Snapshot(run: nil, baseline: nil) }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.schema == Policy.schema, archive.phase == Phase(archive.run) else { throw Policy.unavailable }
            try archive.run?.validate()
            return Snapshot(run: archive.run, baseline: data)
        } catch {
            PlanArchivePolicy.log.error("SOP recovery archive rejected")
            throw Policy.unavailable
        }
    }

    @MainActor func begin(_ before: Snapshot, preview: SOPPreview, project: String,
                          selection: Set<Int>, model: Workspace) throws -> Snapshot {
        guard before.run == nil else { throw Policy.unresolved }
        let run = try SOPRun(preview: preview, project: project, selection: selection)
        return try preflight(run, replacing: before, preview: preview, model: model)
    }

    @MainActor func reserve(_ before: Snapshot, preview: SOPPreview, model: Workspace) throws -> Snapshot {
        guard var run = before.run, run.pending == nil, !run.complete else { throw Policy.unresolved }
        _ = try run.nodes(in: preview)
        guard run.steps.count - run.confirmed.count <= preview.projects.capacity else { throw PlanArchivePolicy.full }
        run.pending = .init(token: UUID(), reservedAt: .now, version: preview.version, receipt: nil)
        return try preflight(run, replacing: before, preview: preview, model: model)
    }

    @MainActor private func preflight(_ run: SOPRun, replacing before: Snapshot,
                                      preview: SOPPreview, model: Workspace) throws -> Snapshot {
        try Task.checkCancellation()
        guard home == model.files.home else { throw Policy.stale }
        try preview.check(model)
        let file = try File(home: home)
        let bytes = try encode(run)
        try file.exclusively {
            try Task.checkCancellation()
            try model.plans.checkRevision(preview.version)
            try file.replaceLocked(bytes, replacing: before.baseline)
        }
        PlanArchivePolicy.log.info("SOP progress checkpoint stored before dispatch")
        return Snapshot(run: run, baseline: bytes)
    }

    // Do not discard an observed receipt when cancellation races a remote write.
    func record(_ receipt: String, for before: Snapshot) throws -> Snapshot {
        guard var run = before.run, var pending = run.pending, pending.receipt == nil,
              SOPRun.validID(receipt), !run.confirmed.contains(receipt) else { throw Policy.stale }
        pending.receipt = receipt
        run.pending = pending
        return try publish(run, replacing: before)
    }

    func confirm(_ receipt: String, instance: UUID, for before: Snapshot) throws -> Snapshot {
        guard var run = before.run, run.pending?.receipt == receipt else { throw Policy.stale }
        run.confirmed.append(receipt)
        run.instances.append(instance)
        run.pending = nil
        return try publish(run, replacing: before)
    }

    func rejected(_ before: Snapshot, proof: TaskNotCreated) throws -> Snapshot {
        guard var run = before.run, let pending = run.pending, pending.receipt == nil else { throw Policy.stale }
        run.pending = nil
        return try publish(run, replacing: before)
    }

    /// A manual match only advances the local journal. There is no fallback
    /// write request and no title-based lookup, even when the receipt was lost.
    @MainActor func reconcile(_ before: Snapshot, link: String, preview: SOPPreview,
                              model: Workspace) async throws -> Snapshot {
        let id = try TaskLinkPolicy.taskID(link)
        guard home == model.files.home, var run = before.run, let pending = run.pending,
              SOPRun.validID(id), !run.confirmed.contains(id),
              pending.receipt == nil || pending.receipt == id else { throw Policy.unresolved }
        try await preview.recheck(model)
        // A second process may still be mutating the same database. Hold its
        // normal exclusion lock through the local commit without reserving or
        // clearing a remote write marker.
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        defer { withExtendedLifetime(lease) {} }
        guard try lease.pending() == nil else { throw Policy.unresolved }
        let store = model.plans
        guard let refreshed = store.lastSync, refreshed >= pending.reservedAt,
              pending.version != store.generation, let catalog = store.catalog,
              let item = store.items.first(where: { $0.remoteID == id && !$0.missing }),
              item.tags.isEmpty, item.due == nil, catalog.plannedDates?[id] == nil,
              catalog.taskMeta?[id]?.flagged != true, catalog.taskMeta?[id]?.estimatedMinutes == nil
        else { throw Policy.unresolved }
        if pending.receipt == nil {
            // Never round the lower bound backwards. Insufficient timestamp
            // precision cannot prove that a same-second duplicate is new.
            guard let added = catalog.taskMeta?[id]?.addedAt, added <= refreshed, added >= pending.reservedAt,
                  catalog.completionStates?[id]?.repeating == false
            else { throw Policy.unresolved }
        }
        try SOPDispatch.inspect(run, preview: preview, model: model, received: item)
        run.confirmed.append(id)
        run.instances.append(item.reviewIdentity)
        run.pending = nil
        return try preflight(run, replacing: before, preview: preview, model: model)
    }

    /// Explicitly close a known result. An ambiguous step can never be erased here.
    func close(_ before: Snapshot) throws -> Snapshot {
        guard let run = before.run, run.pending == nil else { throw Policy.unresolved }
        return try publish(nil, replacing: before)
    }

    private func encode(_ run: SOPRun?) throws -> Data {
        try run?.validate()
        let bytes = try JSONEncoder().encode(Archive(phase: Phase(run), schema: Policy.schema, revision: UUID(), run: run))
        guard bytes.count <= Policy.maxBytes else { throw Policy.unavailable }
        return bytes
    }

    private func publish(_ run: SOPRun?, replacing before: Snapshot) throws -> Snapshot {
        let bytes = try encode(run)
        try File(home: home).publish(bytes, replacing: before.baseline)
        PlanArchivePolicy.log.info("SOP recovery checkpoint updated")
        return Snapshot(run: run, baseline: bytes)
    }
}
