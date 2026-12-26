import AppKit
import SwiftUI
import IsleCore

enum ReportDraftUI {
    static let title = "报告草稿"
    static let pending = "正在保存到本机…"
    static let pinned = "已保存版本"
    static let saved = "已存到本机"
    static let retry = "重试"
    static let fork = "另存新稿"
    static let checkpoint = "保存版本"
    static let marked = "请先完成输入法组词。"
    static let failed = "本机保存失败，输入已保留。"
    static let abandon = "放弃未保存的修改并关闭"
    static let recovery = "来源已变化或不可用。仅显示最近可取回的手写内容。"
    static let back = "返回"
    static let discard = "放弃修改"
    static let cancel = "继续编辑"
    static let gap: CGFloat = 8
}

@MainActor final class ReportSession: ObservableObject {
    private static let sessions = NSHashTable<ReportSession>.weakObjects()
    private static let queue = DispatchQueue(label: Policy.subsystem + ".report-archive", qos: .utility)
    private static var composing: Bool {
        (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }
    // A separate Markdown export can preserve the verified preview even when
    // the draft store is full or another window won the save.
    var canExportText: Bool { !Self.composing }

    static func flushAll() -> Bool {
        let results = sessions.allObjects.map { $0.flush() }
        return !results.contains(false)
    }

    // The queue publishes the result before leaving the group. Only join this session’s write.
    private final class Write: @unchecked Sendable {
        let completion = DispatchGroup()
        var result: Result<ReportJournal, Error>?
        let entry: ReportEntry
        init(_ entry: ReportEntry) { self.entry = entry }
    }
    private let archive: ReportArchive
    private var timer: Task<Void, Never>?
    private var running: Write?
    private var awaitingSnapshot: UUID?
    private var supplement: UUID?
    @Published private(set) var checkpointNext = false
    @Published private(set) var book: ReportJournal?
    @Published private(set) var pending: ReportEntry?
    @Published private(set) var error: String?

    init(home: URL, book: ReportJournal? = nil) {
        archive = ReportArchive(home: home)
        self.book = book
        checkpointNext = book != nil
        Self.sessions.add(self)
    }

    func stage(_ entry: ReportEntry) {
        awaitingSnapshot = entry.snapshot == nil ? entry.id : nil
        pending = entry
        if error == ReportDraftUI.marked { error = nil }
        timer?.cancel()
        guard error == nil else { return }
        timer = Task { [weak self] in
            do {
                repeat { try await Task.sleep(for: ReportPolicy.delay) } while Self.composing
                guard !Task.isCancelled else { return }
                self?.start()
            } catch {}
        }
    }

    // An explicit save can finish before a slow preview. Enrich just that
    // entry without consuming its checkpoint or overwriting later edits.
    func completeSnapshot(_ markdown: String) {
        guard pending == nil, var current = book?.current,
              current.id == awaitingSnapshot, current.snapshot == nil else { return }
        current.snapshot = markdown
        supplement = current.id
        stage(current)
    }

    private func start() {
        guard running == nil, let pending else { return }
        let job = Write(pending)
        running = job
        let previous = book
        let checkpoint = checkpointNext && supplement != job.entry.id
        job.completion.enter()
        Self.queue.async { [archive, weak self] in
            job.result = Result {
                try archive.save(job.entry, id: previous?.id ?? UUID(), expected: previous?.revision,
                                 checkpoint: checkpoint)
            }
            job.completion.leave()
            Task { @MainActor [weak self] in self?.finish(job) }
        }
    }

    private func finish(_ job: Write) {
        guard running === job else { return }
        job.completion.wait()
        let result = job.result
        running = nil
        do {
            guard let result else { throw ReportPolicy.invalid }
            book = try result.get()
            if supplement != job.entry.id { checkpointNext = false }
            supplement = nil
            error = nil
            if pending?.id == job.entry.id { pending = nil }
            else if let pending { stage(pending) }
        } catch {
            self.error = (error as? Problem)?.localizedDescription ?? ReportDraftUI.failed
            ReportPolicy.log.error("Report write failed, retaining pending input")
            timer?.cancel()
        }
    }

    @discardableResult func flush(pin: Bool = false) -> Bool {
        if pending != nil && Self.composing {
            error = ReportDraftUI.marked
            return false
        }
        timer?.cancel()
        if let running { finish(running) }
        timer?.cancel()
        if pending != nil {
            start()
            if let running { finish(running) }
        }
        if pending == nil && pin { checkpointNext = true }
        return pending == nil
    }

    func restore(_ target: UUID) throws -> ReportEntry {
        guard pending == nil, running == nil, let book,
              var next = book.visibleHistory.first(where: { $0.id == target }) else { throw ReportPolicy.stale }
        if case .delivery(let selected) = next.content, case .delivery(var current) = book.current.content {
            current.selection = selected.selection
            next.content = .delivery(current)
        }
        next.id = UUID()
        next.saved = .now
        self.book = try archive.save(next, id: book.id, expected: book.revision, checkpoint: true)
        checkpointNext = true
        return next
    }

    func fork() {
        guard running == nil, pending != nil else { return }
        book = nil
        flush()
    }

    func reset() {
        timer?.cancel()
        if let running { finish(running) }
        timer?.cancel()
        awaitingSnapshot = nil
        supplement = nil
        pending = nil
        book = nil
        error = nil
        checkpointNext = false
    }
}

struct ReportSaveBar: View {
    @ObservedObject var session: ReportSession
    let pin: () -> Void
    let close: () -> Void
    let model: Workspace
    let valid: Bool
    let verify: (ReportEntry) throws -> Void
    let restore: (ReportEntry) throws -> Void
    @UIState private var history: ReportJournal?
    @UIState private var confirm = false

    var body: some View {
        HStack(spacing: ReportDraftUI.gap) {
            if let error = session.error {
                Text(error).foregroundStyle(.red).lineLimit(2).help(error)
                Button(ReportDraftUI.retry) { session.flush() }
                Button(ReportDraftUI.fork) { session.fork() }
                Button(ReportDraftUI.abandon) { confirm = true }
            } else {
                Text(session.pending != nil ? ReportDraftUI.pending :
                        (session.book == nil ? ReportDraftUI.title : (session.checkpointNext ? ReportDraftUI.pinned : ReportDraftUI.saved))).foregroundStyle(.secondary)
                Button(ReportDraftUI.checkpoint, action: pin).keyboardShortcut("s").disabled(!valid)
                if session.book != nil {
                    Button(ReportHistoryUI.title) {
                        if session.flush(pin: true) { history = session.book }
                    }.disabled(!valid || session.book?.visibleHistory.isEmpty != false)
                }
            }
            Spacer()
        }.font(.callout)
        .sheet(item: $history) { book in
            if valid { ReportHistory(model: model, book: book, verify: verify, restore: restore) }
            else { Text(ReportHistoryUI.unavailable).padding() }
        }
        .onChange(of: valid) { _, current in if !current { history = nil } }
        .alert(ReportDraftUI.abandon, isPresented: $confirm) {
            Button(ReportDraftUI.discard, role: .destructive) { session.reset(); close() }
            Button(ReportDraftUI.cancel, role: .cancel) {}
        }
    }
}
