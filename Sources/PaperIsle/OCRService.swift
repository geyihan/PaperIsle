import Foundation
import Combine
import OSLog
import IsleCore

struct OCRProgress: Equatable {
    let item: OCRItem.ID
    let completed: Int
    let total: Int
    var page = 0
    var pages = 0
}

enum OCRStatus: String, CaseIterable {
    case all = "全部", pending = "待处理", ready = "已识别", empty = "未检出", failed = "失败"
}

/// Owns the local, disposable text layer. Never replace an Entry, Segment,
/// revision or library index with machine-recognized text.
@MainActor
final class OCRService: ObservableObject {
    typealias Engine = @Sendable (Data, Source, @Sendable (Int, Int) -> Void) throws -> OCRRecord
    private static let log = Logger(subsystem: Policy.subsystem, category: "recognition")
    private let cache: OCRCache
    private struct CacheFailure: Error { let message: String }

    private let engine: Engine
    private let changed: @MainActor () -> Void
    private var token = UUID()
    private(set) var worker: Task<Void, Never>?
    private var retained: Set<String>?
    @Published private(set) var inventory: OCRInventory?
    @Published private(set) var loading = false
    @Published private(set) var progress: OCRProgress?
    @Published private(set) var cancelling = false
    @Published private(set) var message: String?
    @Published private(set) var issue: String?
    @Published private(set) var index = OCRIndex()
    @Published private(set) var failures = [String: String]()
    @Published private(set) var generation = UUID()

    init(cache: OCRCache = OCRCache(), engine: @escaping Engine = { data, source, progress in
        try OCRRecognizer.recognize(data, for: source, progress: progress)
    }, changed: @escaping @MainActor () -> Void = {}) {
        self.cache = cache
        self.engine = engine
        self.changed = changed
    }

    deinit { worker?.cancel() }

    var busy: Bool { loading || progress != nil }

    func status(_ item: OCRItem) -> OCRStatus {
        OCRStatus.state(index[item.source], failed: failures[item.digest] != nil)
    }

    private func publish() {
        generation = UUID()
        changed()
    }

    /// A new inventory invalidates all old jobs, including page-progress messages.
    /// Only re-read the cache on reload or when the referenced byte set changed.
    func synchronize(_ shelves: [Shelf], reload: Bool = false) {
        let force = reload || busy || issue != nil
        worker?.cancel()
        token = UUID()
        let id = token
        inventory = nil
        progress = nil
        loading = true
        cancelling = false
        message = nil
        issue = nil
        let previous = force ? nil : retained
        worker = Task { [weak self, cache] in
            let builder = Task.detached(priority: .utility) {
                let inventory = try OCRInventory(shelves)
                return (inventory, inventory.digests)
            }
            do {
                let (next, digests) = try await withTaskCancellationHandler(operation: { try await builder.value },
                                                                            onCancel: { builder.cancel() })
                guard let self, self.token == id else { return }
                self.inventory = next
                self.failures = self.failures.filter { digests.contains($0.key) }
                let shouldLoad = previous != digests
                if shouldLoad {
                    let records = try await cache.load(retaining: digests)
                    guard self.token == id, !Task.isCancelled else { return }
                    self.index = OCRIndex(records: records)
                    self.retained = digests
                }
                self.loading = false
                self.worker = nil
                if shouldLoad { self.publish() }
            } catch {
                guard let self, self.token == id else { return }
                self.loading = false
                self.worker = nil
                self.retained = nil
                self.index = OCRIndex()
                self.issue = error.localizedDescription
                Self.log.error("Recognition inventory unavailable, native search preserved")
                self.publish()
            }
        }
    }

    func recognize(_ selection: [OCRItem.ID], version: UUID, rebuild: Bool = false) {
        guard !busy else { return }
        do {
            guard let inventory else { throw OCRRules.stale }
            let jobs = try inventory.batch(selection, version: version).filter {
                rebuild || index[$0.source] == nil || failures[$0.digest] != nil
            }
            guard let first = jobs.first else { message = "所选原件已有本机记录。"; return }
            let references = Dictionary(grouping: selection.compactMap { inventory[$0] }, by: \.digest)
            issue = nil
            message = nil
            let id = UUID()
            token = id
            let trace = id.uuidString
            Self.log.info("Recognition batch started \(trace, privacy: .public), items \(jobs.count)")
            progress = .init(item: first.id, completed: .zero, total: jobs.count)
            worker = Task { [weak self] in
                guard let self, self.token == id else { return }
                var completed = 0, failed = 0, pages = 0
                var stopped = false
                for item in jobs {
                    guard self.token == id else { return }
                    if Task.isCancelled { stopped = true; break }
                    let row = OCRProgress(item: item.id, completed: completed + failed, total: jobs.count)
                    self.progress = row
                    do {
                        let record = try await self.run(item, references: references[item.digest] ?? [item], id: id)
                        guard self.token == id else { return }
                        self.index.records[item.digest] = record
                        self.failures[item.digest] = nil
                        completed += 1
                        pages += record.pages.count
                    } catch is CancellationError {
                        stopped = true
                        break
                    } catch let failure as CacheFailure {
                        guard self.token == id else { return }
                        self.failures[item.digest] = failure.message
                        self.issue = "已暂停后续识别，保留已完成的 \(completed) 份。\(failure.message)"
                        failed += 1
                        Self.log.error("Recognition batch stopped at cache write \(trace, privacy: .public)")
                        break
                    } catch {
                        guard self.token == id else { return }
                        self.failures[item.digest] = error.localizedDescription
                        failed += 1
                        Self.log.error("Recognition item failed \(trace, privacy: .public), code \((error as NSError).code)")
                    }
                }
                guard self.token == id else { return }
                self.progress = nil
                self.cancelling = false
                self.worker = nil
                self.message = (stopped ? "已取消 · " : "上一批 · ") + "已处理 \(completed) 份 · 识别到文字 \(pages) 页 · 失败 \(failed) 份"
                Self.log.info("Recognition batch ended \(trace, privacy: .public), completed \(completed), failed \(failed), cancelled \(stopped)")
                self.publish()
            }
        } catch { issue = error.localizedDescription }
    }

    private func run(_ item: OCRItem, references: [OCRItem], id: UUID) async throws -> OCRRecord {
        let report: @Sendable (Int, Int) -> Void = { [weak self] processed, total in
            Task { @MainActor in
                guard let self, self.token == id, var row = self.progress, row.item == item.id,
                      (1...Policy.maxPages).contains(total), processed >= row.page, processed <= total else { return }
                row.page = processed
                row.pages = total
                self.progress = row
            }
        }
        let task = Task.detached(priority: .utility) { [engine] in
            // A disconnected first mount must not defeat a second selected
            // reference to the same bytes. Never read outside this selection.
            let bytes = try Self.verifiedBytes(references, for: item)
            try Task.checkCancellation()
            let record = try engine(bytes, item.source, report)
            try record.validate()
            guard record.digest == item.digest, record.kind == item.source.attachmentKind else { throw OCRRules.failure }
            try Task.checkCancellation()
            return record
        }
        let record = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        try Task.checkCancellation()
        guard token == id else { throw CancellationError() }
        do { try await cache.store(record) }
        catch is CancellationError { throw CancellationError() }
        catch { throw CacheFailure(message: error.localizedDescription) }
        return record
    }

    nonisolated private static func verifiedBytes(_ references: [OCRItem], for item: OCRItem) throws -> Data {
        var last: Error = OCRRules.stale
        var visited = Set<UUID>()
        for candidate in references where candidate.digest == item.digest &&
            candidate.source.attachmentKind == item.source.attachmentKind &&
            visited.insert(candidate.entry.library.id).inserted {
            try Task.checkCancellation()
            do { return try candidate.bytes() }
            catch is CancellationError { throw CancellationError() }
            catch { last = error }
        }
        throw last
    }

    func cancel() {
        guard progress != nil, !cancelling else { return }
        cancelling = true
        worker?.cancel()
    }

    /// Removal affects only local records. Re-read after partial I/O errors
    /// rather than offering a stale hit for a file which is already gone.
    func remove(_ selection: [OCRItem.ID], version: UUID) {
        guard !busy else { return }
        do {
            guard let inventory else { throw OCRRules.stale }
            removeCache(Set(try inventory.batch(selection, version: version).map(\.digest)))
        } catch { issue = error.localizedDescription }
    }

    func clear() {
        guard !busy else { return }
        removeCache(nil)
    }

    private func removeCache(_ selected: Set<String>?) {
        loading = true
        message = nil
        issue = nil
        let id = UUID()
        token = id
        worker = Task { [weak self, cache] in
            do {
                if let selected { try await cache.remove(selected) }
                else { try await cache.clear() }
                guard let self, self.token == id else { return }
                if let selected {
                    for digest in selected {
                        self.index.records[digest] = nil
                        self.failures[digest] = nil
                    }
                } else {
                    self.index = OCRIndex()
                    self.failures = [:]
                }
                self.message = "已清除本机识别记录，原件保持不变。"
            } catch {
                guard let self, self.token == id else { return }
                let snapshot = try? await cache.load(retaining: self.inventory?.digests ?? [])
                guard self.token == id else { return }
                self.index = OCRIndex(records: snapshot ?? [:])
                self.issue = error.localizedDescription
            }
            guard let self, self.token == id else { return }
            self.loading = false
            self.worker = nil
            self.publish()
        }
    }
}
