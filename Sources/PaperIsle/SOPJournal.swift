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
    fileprivate(set) var lineage: SOPLineage?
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

    init(preview: SOPPreview, project: String, selection: Set<Int>, binding: SOPBinding? = nil) throws {
        let chosen = try SOPSelection(preview: preview, project: project, selection: selection, binding: binding)
        let nodes = chosen.reused.map { $0.0 } + chosen.additions
        let prior = chosen.reused.map { $0.1 }
        self.id = UUID()
        self.key = preview.source.key
        self.digest = try Self.fingerprint(preview, project: project)
        self.project = project
        self.steps = nodes.map { Step(position: $0.id, parent: $0.parentID) }
        confirmed = prior.map(\.remote)
        instances = prior.map(\.instance)
        lineage = SOPLineage(preview: preview, project: project, binding: binding, nodes: nodes, prior: prior)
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
        try lineage?.validate(self)
        for (index, step) in steps.enumerated() {
            if index == lineage?.reused { previous = nil }
            guard (.zero..<Policy.maxRecord).contains(step.position),
                  !known.contains(step.position), previous.map({ $0 < step.position }) ?? true,
                  step.parent.map({ $0 < step.position && known.contains($0) }) ?? true
            else { throw SOPJournal.Policy.unavailable }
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
        let rows = Dictionary(uniqueKeysWithValues: preview.outline.nodes.map { ($0.id, $0) })
        let subset = steps.compactMap { rows[$0.position] }
        try lineage?.check(subset, in: preview, project: project)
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
        static let legacy = 1
        static let schema = 2
        static let maxBytes = 8 * 1024 * 1024
        // A node includes three base64 digests, UUIDs, offsets, JSON keys and
        // one bounded ASCII host ID. Reserve its full size before any write.
        static let bindingBytes = 1024
        static let headerBytes = 1024 + PlanPolicy.maxDepth * (TaskLinkPolicy.maxID + 3)
        // Include the reservation, receipt, instance UUID and JSON separators
        // so the last step can still be reserved after a full-length prefix.
        static let pendingBytes = 256
        static let receiptBytes = TaskLinkPolicy.maxID + 64
        static let full = Problem("本机 SOP 关联记录容量不足，未提交新任务。")

        static func checkSpace(bytes: Int, nodes: Int) throws {
            guard (.zero...SOPOutline.Policy.limit).contains(nodes),
                  (.zero...maxBytes).contains(bytes),
                  bytes <= maxBytes - headerBytes - nodes * bindingBytes
            else { throw full }
        }
        static let unchanged = Problem("所选步骤已有创建记录，无需重复创建。")
        static let ambiguous = Problem("原文与已关联步骤的对应关系不唯一，请先核对变更。")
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
        let bindings: [SOPBinding]?
        let retired: SOPRun?
    }
    struct Snapshot: Sendable, Equatable {
        let run: SOPRun?
        let bindings: [SOPBinding]
        // Schema 1 could leave one confirmed run whose source no longer
        // exists. Its receipts are evidence, never a guessed association.
        let retired: SOPRun?
        fileprivate let baseline: Data?

        func available(_ remote: String, _ instance: UUID) -> Bool {
            retired?.confirmed.contains(remote) != true && retired?.instances.contains(instance) != true &&
                !bindings.contains { $0.nodes.contains { $0.remote == remote || $0.instance == instance } }
        }

        func binding(_ key: EntryKey, _ project: String) -> SOPBinding? {
            bindings.first { $0.key == key && $0.project == project }
        }
    }
    let home: URL

    /// A snapshot already passed decoding and structural checks. Match its
    /// exact on-disk bytes instead of decoding all bindings on every action.
    /// Mutations still perform their own compare-and-replace under lock.
    func checkCurrent(_ snapshot: Snapshot) throws {
        guard try File(home: home).read() == snapshot.baseline else { throw Policy.stale }
    }

    func read() throws -> Snapshot {
        do {
            guard let data = try File(home: home).read() else { return Snapshot(run: nil, bindings: [], retired: nil, baseline: nil) }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.phase == Phase(archive.run) else { throw Policy.unavailable }
            let bindings: [SOPBinding]
            switch archive.schema {
            case Policy.legacy where archive.bindings == nil && archive.run?.lineage == nil && archive.retired == nil: bindings = []
            case Policy.schema:
                guard let saved = archive.bindings else { throw Policy.unavailable }
                try SOPBinding.validate(saved)
                bindings = saved
            default: throw Policy.unavailable
            }
            if let retired = archive.retired {
                try retired.validate()
                guard retired.pending == nil, retired.lineage == nil, !retired.confirmed.isEmpty,
                      retired.id != archive.run?.id else { throw Policy.unavailable }
                for binding in bindings {
                    guard binding.nodes.allSatisfy({
                        retired.allowsAdoption($0.remote, instance: $0.instance, key: binding.key, project: binding.project)
                    }) else { throw Policy.unavailable }
                }
            }
            if let run = archive.run {
                try run.validate()
                if let lineage = run.lineage {
                    try verifyHistory(run, lineage: lineage, bindings: bindings)
                    if let retired = archive.retired {
                        guard Set(run.confirmed.dropFirst(lineage.reused)).isDisjoint(with: retired.confirmed),
                              Set(run.instances.dropFirst(lineage.reused)).isDisjoint(with: retired.instances)
                        else { throw Policy.unavailable }
                    }
                } else if !bindings.isEmpty || archive.retired != nil {
                    throw Policy.unavailable
                }
            }
            return Snapshot(run: archive.run, bindings: bindings, retired: archive.retired, baseline: data)
        } catch {
            PlanArchivePolicy.log.error("SOP recovery archive rejected")
            throw Policy.unavailable
        }
    }

    // The run and the bindings can each be structurally valid yet belong
    // to different revisions. Reject a replay before enabling any action.
    private func verifyHistory(_ run: SOPRun, lineage: SOPLineage, bindings: [SOPBinding]) throws {
        let prior = bindings.first { $0.key == run.key && $0.project == run.project }
        try lineage.checkPrior(prior)
        guard prior?.id == lineage.bindingID || (prior == nil && !bindings.contains { $0.id == lineage.bindingID }),
              prior?.folders == nil || prior?.folders == lineage.folders,
              bindings.reduce(0, { $0 + $1.nodes.count }) + run.steps.count - lineage.reused <= PlanPolicy.maxRemote
        else { throw Policy.unavailable }
        let newIDs = Set(lineage.marks.dropFirst(lineage.reused).map(\.id))
        let positions = Set(run.steps.dropFirst(lineage.reused).map(\.position))
        for binding in bindings {
            for node in binding.nodes {
                guard !newIDs.contains(node.id),
                      binding.id != lineage.bindingID || node.edition != lineage.edition ||
                      !positions.contains(node.position) else { throw Policy.unavailable }
            }
        }
        if !run.confirmed.isEmpty { _ = try lineage.merging(run, into: bindings) }
    }

    @MainActor func begin(_ before: Snapshot, preview: SOPPreview, project: String,
                          selection: Set<Int>, model: Workspace) throws -> Snapshot {
        guard before.run == nil else { throw Policy.unresolved }
        var run = try SOPRun(preview: preview, project: project, selection: selection,
                             binding: before.binding(preview.source.key, project))
        guard let catalog = model.plans.catalog else { throw Policy.stale }
        let nodes = try run.nodes(in: preview)
        try run.lineage?.seal(nodes, catalog: catalog)
        if !run.confirmed.isEmpty {
            try SOPDispatch.inspect(run, preview: preview, model: model)
            _ = try run.lineage?.merging(run, into: before.bindings)
        }
        guard before.bindings.reduce(0, { $0 + $1.nodes.count }) + run.steps.count - run.confirmed.count <= PlanPolicy.maxRemote
        else { throw PlanArchivePolicy.full }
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
        var run = run
        if run.lineage == nil {
            run.lineage = try SOPLineage(preview: preview, project: run.project, binding: nil,
                                         nodes: run.nodes(in: preview), prior: [])
        }
        let bytes = try encode(run, bindings: before.bindings, retired: before.retired)
        // The archive can hit its byte limit before the node limit when many
        // projects have long paths. Leave room for receipts and final merging.
        if run.pending != nil || before.run == nil {
            let pending = run.pending == nil ? Policy.pendingBytes : .zero
            let receipts = (run.steps.count - run.confirmed.count) * Policy.receiptBytes
            try Policy.checkSpace(bytes: bytes.count + pending + receipts,
                                  nodes: run.steps.count - (run.lineage?.reused ?? .zero))
        }
        try file.exclusively {
            try Task.checkCancellation()
            try model.plans.checkRevision(preview.version)
            try file.replaceLocked(bytes, replacing: before.baseline)
        }
        PlanArchivePolicy.log.info("SOP progress checkpoint stored before dispatch")
        return Snapshot(run: run, bindings: before.bindings, retired: before.retired, baseline: bytes)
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
        guard var run = before.run, run.pending?.receipt == receipt, before.available(receipt, instance) else { throw Policy.stale }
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
              before.available(id, item.reviewIdentity)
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
    func close(_ before: Snapshot, preview: SOPPreview? = nil, archiveLegacy: Bool = false) throws -> Snapshot {
        guard let run = before.run, run.pending == nil else { throw Policy.unresolved }
        var bindings = before.bindings
        if !run.confirmed.isEmpty {
            let lineage: SOPLineage
            if let proof = run.lineage { lineage = proof }
            else if let preview {
                lineage = try SOPLineage(preview: preview, project: run.project, binding: nil,
                                         nodes: run.nodes(in: preview), prior: [])
            } else if archiveLegacy, before.retired == nil, bindings.isEmpty {
                let bytes = try encode(nil, bindings: bindings, retired: run)
                try File(home: home).publish(bytes, replacing: before.baseline)
                PlanArchivePolicy.log.info("SOP legacy receipts archived without inferred associations")
                return Snapshot(run: nil, bindings: bindings, retired: run, baseline: bytes)
            } else { throw Policy.stale }
            bindings = try lineage.merging(run, into: bindings)
        }
        return try publish(nil, replacing: before, bindings: bindings)
    }

    private func encode(_ run: SOPRun?, bindings: [SOPBinding], retired: SOPRun?) throws -> Data {
        try run?.validate()
        let bytes = try JSONEncoder().encode(Archive(phase: Phase(run), schema: Policy.schema, revision: UUID(), run: run, bindings: bindings, retired: retired))
        guard bytes.count <= Policy.maxBytes else { throw Policy.unavailable }
        return bytes
    }

    @MainActor func saveBindings(_ bindings: [SOPBinding], replacing before: Snapshot,
                                 preview: SOPPreview, model: Workspace) throws -> Snapshot {
        guard home == model.files.home, before.run == nil else { throw Policy.stale }
        try SOPBinding.validate(bindings)
        let bytes = try encode(nil, bindings: bindings, retired: before.retired)
        let file = try File(home: home)
        try file.exclusively {
            try Task.checkCancellation()
            try preview.check(model)
            try file.replaceLocked(bytes, replacing: before.baseline)
        }
        return Snapshot(run: nil, bindings: bindings, retired: before.retired, baseline: bytes)
    }

    private func publish(_ run: SOPRun?, replacing before: Snapshot, bindings: [SOPBinding]? = nil) throws -> Snapshot {
        let saved = bindings ?? before.bindings
        let bytes = try encode(run, bindings: saved, retired: before.retired)
        try File(home: home).publish(bytes, replacing: before.baseline)
        PlanArchivePolicy.log.info("SOP recovery checkpoint updated")
        return Snapshot(run: run, bindings: saved, retired: before.retired, baseline: bytes)
    }
}
