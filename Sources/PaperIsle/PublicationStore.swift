import Foundation
import Darwin
import CryptoKit
import OSLog
import IsleCore

enum PublicationPolicy: LocalArchivePolicy {
    static let file = "publications.json"
    static let schema = 1
    static let maxItems = 128
    static let maxBytes = Policy.mebibyte
    static let digestLength = SHA256.byteCount * 2
    static let digestAlphabet = Set("0123456789abcdef".utf8)
    static let unavailable = Problem("本机发布记录无法安全读取或写入。已暂停发布，原有共享库仍可阅读。")
    static let stale = Problem("发布关联已变化。请刷新知识库，再重新预览。")
    static let changed = Problem("发布源已变化或不可写。请刷新后重新选择原知识库和文件夹。")
    static let invalidPath = Problem("请选择本机或已连接磁盘上的有效文件夹。")
    static let overlap = Problem("共享目录须独立于本机资料、已挂载的库和其他发布目录。")
    static let full = Problem("本机最多保留 \(maxItems) 个发布关联。")
    static let mismatch = Problem("当前来源或目标路径与本机发布记录不符，已停止发布。")
    static let log = Logger(subsystem: Policy.subsystem, category: "publication")

    static func validate(_ url: URL) throws {
        typealias Limits = ImportScan.Limits
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == Limits.allowedHost,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix(Limits.root), url.path != Limits.root, url.path.utf8.count < Int(PATH_MAX),
              url.path.rangeOfCharacter(from: .controlCharacters) == nil,
              !url.pathComponents.contains(Limits.dot), !url.pathComponents.contains(Limits.parent)
        else { throw invalidPath }
    }

    static func validate(path: String) throws {
        guard path.hasPrefix(ImportScan.Limits.root), path.utf8.count < Int(PATH_MAX),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalidPath }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard url.path == path else { throw invalidPath }
        try validate(url)
    }

    // No filesystem access on launch, including disconnected network mounts.
    static func intersects(_ lhs: URL, _ rhs: URL) -> Bool {
        typealias Limits = ImportScan.Limits
        func parts(_ url: URL) -> [String] {
            var components = url.standardizedFileURL.pathComponents.dropFirst().map { $0.lowercased() }
            if let first = components.first, Limits.privateAliases.contains(first) {
                components.insert(Limits.privateRoot, at: components.startIndex)
            }
            return components
        }
        let a = parts(lhs), b = parts(rhs)
        return a.starts(with: b) || b.starts(with: a)
    }
}

struct PublicationRecord: Codable, Equatable, Identifiable, Sendable {
    struct Version: Codable, Equatable, Sendable {
        let revision: UUID
        let digest: String
        let name: String
        let documentCount: Int
        let date: Date

        func validate() throws {
            guard digest.utf8.count == PublicationPolicy.digestLength,
                  digest.utf8.allSatisfy(PublicationPolicy.digestAlphabet.contains),
                  name.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size,
                  try name.checked("共享库名称", limit: Policy.maxName) == name,
                  (0...Policy.maxTopics).contains(documentCount),
                  date > .distantPast, date < .distantFuture else { throw PublicationPolicy.unavailable }
        }
    }

    let id: UUID
    let sourceID: UUID
    let sourcePath: String
    let folderID: UUID?
    let path: String
    let version: Version
    let pending: Bool
    let prior: Version?

    var name: String { version.name }
    var date: Date { version.date }
    var documentCount: Int { version.documentCount }
    var revision: UUID? { pending ? prior?.revision : version.revision }
    var destination: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var scope: Scope { .place(sourceID, folderID) }

    func validate() throws {
        try PublicationPolicy.validate(path: sourcePath)
        try PublicationPolicy.validate(path: path)
        guard sourceID != id, pending || prior == nil, prior?.revision != version.revision,
              !PublicationPolicy.intersects(destination, URL(fileURLWithPath: sourcePath, isDirectory: true))
        else { throw PublicationPolicy.unavailable }
        try version.validate()
        try prior?.validate()
    }

    /// After an interruption only the two recorded states can be accepted. The core
    /// verifies the exact digest, identity and every referenced file under its lock.
    func observedVersion() throws -> Version? {
        guard pending else { return version }
        if prior == nil, !FileManager.default.fileExists(atPath: destination.appending(path: Policy.manifest).path) {
            return nil
        }
        let current = try LibraryStore.load(at: destination)
        guard current.id == id else { throw PublicationPolicy.mismatch }
        if current.revision == version.revision { return version }
        guard let prior, current.revision == prior.revision else { throw PublicationPolicy.stale }
        return prior
    }
}

struct PublicationStore: Sendable {
    private typealias Settings = PublicationPolicy
    private typealias File = LocalArchiveFile<Settings>
    private struct Archive: Codable {
        let schema: Int
        let items: [PublicationRecord]

        func validate() throws {
            guard schema == Settings.schema, items.count <= Settings.maxItems,
                  Set(items.map(\.id)).count == items.count,
                  Set(items.map(\.scope)).count == items.count,
                  Set(items.map(\.path)).count == items.count else { throw Settings.unavailable }
            for item in items { try item.validate() }
        }
    }

    private let home: URL
    private let baseline: Data?
    let items: [PublicationRecord]

    static func load(home: URL = Desktop.home) throws -> Self {
        do {
            let file = try File(home: home)
            let data = try file.read()
            var items = [PublicationRecord]()
            if let data {
                let archive = try JSONDecoder().decode(Archive.self, from: data)
                try archive.validate()
                items = archive.items
            }
            Settings.log.info("Loaded publication records: \(items.count, privacy: .public)")
            return Self(home: home, baseline: data, items: items)
        } catch {
            Settings.log.error("Publication archive unavailable, writes disabled")
            throw Settings.unavailable
        }
    }

    func record(for source: UUID, folderID: UUID?) -> PublicationRecord? {
        items.first { $0.sourceID == source && $0.folderID == folderID }
    }

    private func encoded(_ next: [PublicationRecord]) throws -> Data {
        let archive = Archive(schema: Settings.schema, items: next)
        try archive.validate()
        let data = try JSONEncoder().encode(archive)
        guard data.count <= Settings.maxBytes else { throw Settings.full }
        return data
    }

    func forgetting(_ record: PublicationRecord) throws -> Self {
        guard items.contains(record) else { throw Settings.stale }
        let next = items.filter { $0.id != record.id }
        let data = try encoded(next)
        try File(home: home).publish(data, replacing: baseline)
        Settings.log.info("Removed local publication record, remaining: \(next.count, privacy: .public)")
        return Self(home: home, baseline: data, items: next)
    }

    private func check(source: Library, folderID: UUID?, to destination: URL, mounts: [Mount]) throws -> PublicationRecord? {
        try Settings.validate(destination)
        try Settings.validate(source.root)
        let existing = record(for: source.id, folderID: folderID)
        if let existing {
            guard existing.sourcePath == source.root.path, existing.path == destination.path else { throw Settings.mismatch }
        } else if items.count >= Settings.maxItems { throw Settings.full }

        guard !Settings.intersects(home, destination),
              !Settings.intersects(source.root, destination),
              !items.contains(where: { $0.id != existing?.id && Settings.intersects($0.destination, destination) })
        else { throw Settings.overlap }
        for mount in mounts {
            if mount.mode == .readOnly, mount.id == existing?.id, mount.path == destination.path { continue }
            guard mount.id != existing?.id, !Settings.intersects(mount.url, destination) else { throw Settings.overlap }
        }
        return existing
    }

    func prepare(_ source: Library, folderID: UUID?, to destination: URL, mounts: [Mount]) throws -> PublicationPlan {
        let item = try check(source: source, folderID: folderID, to: destination, mounts: mounts)
        let expected = try item?.observedVersion()
        return try LibraryStore.planPublication(source, folderID: folderID, to: destination, targetID: item?.id ?? UUID(),
                                                expectedRevision: expected?.revision, expectedDigest: expected?.digest)
    }

    /// Resolving a pending record only changes the local archive. The previous
    /// manifest was verified by prepare, even if the preview has no content changes.
    func reconciled(with plan: PublicationPlan) throws -> Self {
        guard let record = record(for: plan.source.id, folderID: plan.folderID), record.pending,
              let previous = plan.previous else { return self }
        guard record.id == previous.id, record.sourcePath == plan.source.root.path,
              record.path == previous.root.path,
              let verified = [record.version, record.prior].compactMap({ $0 }).first(where: {
                  $0.revision == previous.revision && $0.digest == plan.previousDigest
              }) else { throw Settings.stale }
        let restored = PublicationRecord(id: record.id, sourceID: record.sourceID, sourcePath: record.sourcePath,
                                         folderID: record.folderID, path: record.path, version: verified,
                                         pending: false, prior: nil)
        let next = items.map { $0.id == restored.id ? restored : $0 }
        let data = try encoded(next)
        try File(home: home).publish(data, replacing: baseline)
        Settings.log.info("Reconciled interrupted publication with verified target")
        return Self(home: home, baseline: data, items: next)
    }

    struct Result: Sendable {
        let store: PublicationStore
        let library: Library
    }

    func commit(_ plan: PublicationPlan, mounts: [Mount]) throws -> Result {
        let source = plan.source, target = plan.preview, folder = plan.folderID
        let item = try check(source: source, folderID: folder, to: target.root, mounts: mounts)
        let old = try item?.observedVersion()
        guard item == nil || item?.id == target.id, old?.revision == plan.previous?.revision,
              old?.digest == plan.previousDigest else { throw Settings.stale }
        let version = PublicationRecord.Version(revision: target.revision, digest: plan.manifestDigest,
                                                name: target.name, documentCount: target.documents.count, date: Date())
        func records(pending: Bool) -> [PublicationRecord] {
            let record = PublicationRecord(id: target.id, sourceID: source.id, sourcePath: source.root.path,
                                           folderID: folder, path: target.root.path, version: version,
                                           pending: pending, prior: pending ? old : nil)
            return [record] + items.filter { $0.scope != record.scope }
        }
        let staged = records(pending: true), final = records(pending: false)
        let reservation = try encoded(staged), done = try encoded(final)
        let file = try File(home: home)
        return try file.exclusively {
            // Record both possible revisions before modifying a second filesystem.
            try file.replaceLocked(reservation, replacing: baseline)
            let library: Library
            do {
                library = try LibraryStore.publish(plan)
            } catch {
                do { try file.replaceLocked(try encoded(items), replacing: reservation) }
                catch { Settings.log.error("Local publication rollback interrupted, recovery needed") }
                throw error
            }
            do {
                try file.replaceLocked(done, replacing: reservation)
                return Result(store: Self(home: home, baseline: done, items: final), library: library)
            } catch {
                Settings.log.error("Shared library committed, local record pending verification")
                return Result(store: Self(home: home, baseline: reservation, items: staged), library: library)
            }
        }
    }
}
