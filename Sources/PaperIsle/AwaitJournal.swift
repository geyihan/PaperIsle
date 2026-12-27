import Foundation
import IsleCore
import CryptoKit
import OSLog

struct AwaitRecord: Codable, Equatable, Sendable {
    let token: UUID
    let source: String
    let instance: UUID
    let modified: Int64
    let project: String
    let parent: String?
    let tag: String
    let follow: Date
    let titleDigest: Data
    let documents: [EntryKey]
    let started: Date
    var folders = [String]()
    var phase = AwaitPhase.creating
    var waiting: String?

    static func digest(_ title: String) -> Data { Data(SHA256.hash(data: Data(title.utf8))) }

    func validate() throws {
        let ids = [source, project, tag] + [parent, waiting].compactMap { $0 }
        guard ids.allSatisfy({ TaskLinkPolicy.validID($0) && !TaskLinkPolicy.isOccurrenceID($0) }),
              follow > started, folders.count <= PlanPolicy.maxDepth,
              Set(folders).count == folders.count, folders.allSatisfy(TaskLinkPolicy.validID),
              parent != source, waiting != source, waiting == nil || waiting != parent,
              (phase == .creating) == (waiting == nil),
              titleDigest.count == SHA256.byteCount, Set(documents).count == documents.count,
              documents.count <= MaterialPolicy.perTask else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(started)
        try PlanPolicy.validateDate(follow)
        try OmniCatalog.CompletionState.validateRevision(modified)
    }

    static func followDate(from date: Date, days: Int, calendar: Calendar = PlanPolicy.calendar) throws -> Date {
        try PlanPolicy.validateDate(date)
        guard ActionRules.Limits.follow.contains(days) else { throw PlanPolicy.invalid }
        var result = date, remaining = days
        for _ in 0..<(days * PlanPolicy.weekDays) {
            guard let next = calendar.date(byAdding: .day, value: 1, to: result) else { throw PlanPolicy.invalid }
            result = next
            if !calendar.isDateInWeekend(next) { remaining -= 1 }
            if remaining == .zero { try PlanPolicy.validateDate(result); return result }
        }
        throw PlanPolicy.invalid
    }

    func checkPair(_ snapshot: OmniSnapshot, finished: Bool, scope: PlanWorkScope) throws {
        try validate()
        guard try OmniSafety.ancestry(project, in: snapshot.catalog, scope: scope) == folders,
              let waiting, let original = snapshot.items.first(where: { $0.id == source }),
              let created = snapshot.items.first(where: { $0.id == waiting }),
              original.status == (finished ? .completed : .open), created.status == .open,
              Self.digest(created.title) == titleDigest, created.tags.map(\.id) == [tag],
              snapshot.catalog.taskMeta?[waiting]?.deferDate == follow,
              snapshot.catalog.displayOnly?.contains(waiting) == false,
              snapshot.catalog.droppedTagIDs?.contains(tag) != true,
              snapshot.catalog.tagMeta?[tag]?.status == .onHold,
              snapshot.catalog.projects.first(where: { $0.id == project })?.status == .active
        else { throw OmniSafety.unknown }
        for row in [original, created] {
            guard row.project?.id == project, snapshot.catalog.parents[row.id] == parent,
                  !snapshot.catalog.parents.values.contains(row.id),
                  let state = snapshot.catalog.completionStates?[row.id], !state.past, !state.repeating,
                  finished || row.id != source || state.modified == modified
            else { throw OmniSafety.unknown }
        }
    }
}

/// Journal contains stable references and a title checksum. No titles, text,
/// automation scripts or retry payloads survive an interrupted operation.
struct AwaitJournal {
    enum Policy: LocalArchivePolicy {
        static let file = "await-operations.json"
        static let maxBytes = 4 * 1_024 * 1_024
        static let unavailable = Problem("等待操作记录不可用，已停止写入。请核对本机文件。")
        static let stale = Problem("存在待核对的等待操作，请先核对结果。")
    }
    struct Origin: Codable, Equatable, Sendable {
        let source: String
        let started: Date
    }
    struct State: Codable, Equatable, Sendable {
        var pending: AwaitRecord?
        var origins = [String:Origin]()
        func validate() throws {
            try pending?.validate()
            guard origins.count <= PlanPolicy.maxRemote else { throw Policy.unavailable }
            for (id, item) in origins {
                guard TaskLinkPolicy.validID(id), TaskLinkPolicy.validID(item.source), id != item.source,
                      !TaskLinkPolicy.isOccurrenceID(id), !TaskLinkPolicy.isOccurrenceID(item.source)
                else { throw Policy.unavailable }
                try PlanPolicy.validateDate(item.started)
            }
        }
    }
    let home: URL
    private typealias File = LocalArchiveFile<Policy>

    private func decode(_ data: Data?) throws -> State {
        let value = try data.map { try JSONDecoder().decode(State.self, from: $0) } ?? State()
        try value.validate()
        return value
    }
    func read() throws -> State { try decode(File(home: home).read()) }
    func change(_ before: AwaitRecord?, to next: AwaitRecord?, live: Set<String>? = nil) throws {
        let file = try File(home: home)
        let baseline = try file.read()
        var value = try decode(baseline)
        guard value.pending == before else { throw Policy.stale }
        if let next {
            if var old = before {
                guard old.phase.permits(next.phase) else { throw Policy.stale }
                old.phase = next.phase
                if old.waiting == nil { old.waiting = next.waiting }
                guard old == next else { throw Policy.stale }
            } else if next.phase != .creating { throw Policy.stale }
        }
        if let live {
            guard let before, before.phase == .linking, let id = before.waiting,
                  live.contains(id), next == nil else { throw Policy.stale }
            value.origins = value.origins.filter { live.contains($0.key) }
            value.origins[id] = Origin(source: before.source, started: before.started)
        }
        value.pending = next
        try value.validate()
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= Policy.maxBytes else { throw Policy.unavailable }
        try file.publish(bytes, replacing: baseline)
        let stage = next?.phase.rawValue ?? "closed"
        OmniWritePolicy.log.info("Await operation state \(stage, privacy: .public)")
    }
    func clearHistory(checking: () throws -> Void = {}) throws {
        let file = try File(home: home)
        let baseline = try file.read()
        guard let baseline else { return }
        let state = try decode(baseline)
        guard state.pending == nil else { throw Policy.stale }
        guard !state.origins.isEmpty else { return }
        let empty = try JSONEncoder().encode(State())
        try file.exclusively {
            try checking()
            try file.replaceLocked(empty, replacing: baseline)
        }
    }
}
