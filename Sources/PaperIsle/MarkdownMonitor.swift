import Foundation
import IsleCore
import IsleStorage
import OSLog

enum MarkdownScanDecision: Equatable, Sendable {
    case rejected, unchanged, settle, apply

    static func check(_ next: Library, against prior: Library, settled: UUID? = nil) -> Self {
        guard next.markdownNative, prior.markdownNative, next.id == prior.id, next.root == prior.root else {
            return .rejected
        }
        if next.revision == prior.revision, next.name == prior.name, next.folders == prior.folders,
           next.documents == prior.documents,
           zip(next.documents, prior.documents).allSatisfy({ $0.body.utf8.elementsEqual($1.body.utf8) }) {
            return .unchanged
        }
        // A remove event may just be the first half of an editor's atomic save.
        // Only accept absence after the same complete disk revision is seen twice.
        if settled != next.revision {
            let documents = Set(next.documents.map(\.id)), folders = Set(next.folders.map(\.id))
            if prior.documents.contains(where: { !documents.contains($0.id) }) ||
               prior.folders.contains(where: { !folders.contains($0.id) }) { return .settle }
        }
        return .apply
    }
}

enum MarkdownWatchPolicy {
    static let debounce: Duration = .milliseconds(450)
    static let settle: Duration = .milliseconds(900)
    static let retry: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]
    static let unavailable = "自动刷新暂停，已保留上次完整内容。请检查文件、云端同步和冲突。"
    static let replaced = "库标识或格式已改变，已停止载入新内容。"
    static let manual = "无法监听此位置，请使用手动刷新。"
    static let download = "下载所需的 iCloud 文件"
    static let waiting = "已请求下载。文件就绪后将重新核对。"
    static let retryNow = "重新检查磁盘内容"
    static let conflict = "原文已在外部修改或移走。本机修改只能存为草稿，保存原文已停用。"
    static let changed = "检测到外部修改，正在保留本机草稿。"
}

struct MarkdownRefresh: Sendable {
    let library: Library
    let decision: MarkdownScanDecision
    let hints: [UUID: [UUID]]

    init(next: Library, prior: Library, settled: UUID? = nil) throws {
        library = next
        decision = MarkdownScanDecision.check(next, against: prior, settled: settled)
        hints = decision == .apply ? try MarkdownIdentityHints.proposals(prior: prior, current: next) : [:]
    }
}

/// One serial scan per mount. The callback is a hint only. A second hint
/// invalidates a running scan, and an unmount invalidates even queued callbacks.
@MainActor
final class MarkdownMonitor {
    typealias Load = @Sendable (URL) throws -> Library
    private typealias Rule = MarkdownWatchPolicy
    @MainActor private final class Watch {
        let mount: Mount
        var stream: MarkdownEventStream?
        var task: Task<Void, Never>?
        var token = UUID()
        var attempts = 0
        init(_ mount: Mount) { self.mount = mount }
        deinit { task?.cancel() }
    }

    private weak var workspace: Workspace?
    private var watches = [UUID: Watch]()
    private let load: Load
    private let live: Bool

    init(_ workspace: Workspace, live: Bool = true, load: @escaping Load = { try LibraryStore.load(at: $0) }) {
        self.workspace = workspace
        self.live = live
        self.load = load
    }

    func synchronize(_ shelves: [Shelf]) {
        let native = shelves.filter { $0.library.markdownNative && $0.mode != .example }
        for (id, watch) in watches where !native.contains(where: { $0.mount == watch.mount }) {
            watch.stream?.stop()
            watch.task?.cancel()
            watches[id] = nil
            workspace?.markdownNotice(nil, id: id)
        }
        for shelf in native where watches[shelf.id] == nil {
            let watch = Watch(shelf.mount)
            watches[shelf.id] = watch
            guard live else { continue }
            start(watch)
            // Catch the interval between the first load and stream creation.
            enqueue(watch, delay: Rule.debounce)
        }
    }

    private func start(_ watch: Watch) {
        watch.stream?.stop()
        watch.stream = MarkdownEventStream(root: watch.mount.url) { [weak self, weak watch] in
            Task { @MainActor [weak self, weak watch] in
                guard let self, let watch, self.watches[watch.mount.id] === watch else { return }
                self.signal(watch.mount.id)
            }
        }
        if watch.stream == nil {
            Desktop.log.error("Could not start native Markdown stream")
            workspace?.markdownNotice(Rule.manual, id: watch.mount.id)
        }
    }

    func signal(_ id: UUID) {
        guard let watch = watches[id] else { return }
        watch.attempts = 0
        enqueue(watch, delay: Rule.debounce)
    }

    private func enqueue(_ watch: Watch, delay: Duration, settled: UUID? = nil) {
        let previous = watch.task
        previous?.cancel()
        let token = UUID()
        watch.token = token
        watch.task = Task { [weak self, weak watch] in
            await previous?.value
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let watch, self.current(watch, token) else { return }
            await self.scan(watch, token, settled: settled)
            if watch.token == token { watch.task = nil }
        }
    }

    private func current(_ watch: Watch, _ token: UUID) -> Bool {
        !Task.isCancelled && watch.token == token && watches[watch.mount.id] === watch
    }

    private func scan(_ watch: Watch, _ token: UUID, settled: UUID?) async {
        let id = watch.mount.id
        guard let model = workspace, let prior = model.shelves.first(where: { $0.mount == watch.mount })?.library else { return }
        guard model.canRefreshMarkdown(id) else { enqueue(watch, delay: Rule.debounce); return }
        let job = Task.detached(priority: .utility) { [load] in
            try MarkdownRefresh(next: load(prior.root), prior: prior, settled: settled)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard current(watch, token) else { return }
            guard model.canRefreshMarkdown(id),
                  model.shelves.contains(where: { $0.mount == watch.mount && $0.library.revision == prior.revision })
            else { enqueue(watch, delay: Rule.debounce); return }
            switch result.decision {
            case .settle:
                enqueue(watch, delay: Rule.settle, settled: result.library.revision)
                return
            case .rejected:
                model.markdownNotice(Rule.replaced, id: id)
                return
            case .apply:
                model.applyMarkdown(result, to: watch.mount)
            case .unchanged: break
            }
            if live && (watch.stream == nil || watch.attempts > 0) { start(watch) }
            watch.attempts = 0
            model.markdownNotice(live && watch.stream == nil ? Rule.manual : nil, id: id)
        } catch {
            guard current(watch, token) else { return }
            if watch.attempts < Rule.retry.count {
                let delay = Rule.retry[watch.attempts]
                watch.attempts += 1
                enqueue(watch, delay: delay)
            } else {
                model.markdownNotice(Rule.unavailable, id: id)
            }
            Desktop.log.info("Markdown rescan incomplete, retained last snapshot, retry: \(watch.attempts, privacy: .public)")
        }
    }
}
