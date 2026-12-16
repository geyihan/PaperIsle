import Combine
import Foundation
import IsleCore
import OSLog

extension Workspace {
    var canOpenTopic: Bool {
        guard activeEditorID == nil, panel == nil, !inProgress, !busySearching,
              (TopicPolicy.minDocuments...TopicPolicy.maxDocuments).contains(checked.count),
              let id = checked.first?.library, checked.allSatisfy({ $0.library == id }) else { return false }
        return shelves.contains { $0.id == id }
    }

    func showTopic() {
        guard canOpenTopic, let shelf = shelves.first(where: { $0.id == checked.first?.library }) else { return }
        do {
            panel = .topic(try TopicSelection(shelf: shelf, ids: Set(checked.map(\.document))))
        } catch { report(error) }
    }
}

private enum TopicStatus {
    static let log = Logger(subsystem: Policy.subsystem, category: "topic")
    static let stopped = "已取消。已经发送的内容无法撤回。"
    static let stale = "所选文档或原件已变更，或知识库无法核验。请关闭窗口，刷新后重新选择。"
}

@MainActor
final class TopicSession: ObservableObject {
    typealias Generator = (TopicPreview) async throws -> TopicReport
    typealias Shelves = @MainActor () -> [Shelf]
    enum Activity { case generating, output }

    let selection: TopicSelection
    @Published private(set) var ids: Set<UUID>
    @Published private(set) var focus = ""
    @Published private(set) var includeNotes = false
    @Published private(set) var revision = UUID()
    @Published private(set) var preview: TopicPreview?
    @Published private(set) var report: TopicReport?
    @Published private(set) var activity: Activity?
    @Published private(set) var issue: String?
    @Published private(set) var notice: String?

    private(set) var operation: Task<Void, Never>?
    private let shelves: Shelves

    init(selection: TopicSelection, shelves: @escaping Shelves) {
        self.selection = selection
        self.ids = Set(selection.documents.map(\.id))
        self.shelves = shelves
    }

    func select(_ id: UUID, enabled: Bool) {
        guard activity == nil, ids.contains(id) != enabled, selection.documents.contains(where: { $0.id == id }) else { return }
        if enabled { ids.insert(id) } else { ids.remove(id) }
        invalidate()
    }

    func setFocus(_ value: String) {
        guard activity == nil, !value.utf8.elementsEqual(focus.utf8) else { return }
        focus = value
        invalidate()
    }

    func setIncludeNotes(_ value: Bool) {
        guard activity == nil, value != includeNotes else { return }
        includeNotes = value
        invalidate()
    }

    private func invalidate() {
        preview = nil
        report = nil
        issue = nil
        notice = nil
        revision = UUID()
    }

    // SwiftUI cancels the previous preparation on edits. Also fence its result
    // by revision so an older preview cannot authorize a newer request.
    func prepare() async {
        guard activity == nil, preview == nil else { return }
        let current = revision
        do {
            let prepared = try await Self.background { [selection, focus, includeNotes, ids] in
                let subset = try TopicSelection(shelf: selection.shelf, ids: ids)
                return try TopicPreview(selection: subset, focus: focus, includeNotes: includeNotes)
            }
            guard current == revision else { return }
            try prepared.selection.validate(shelves: shelves())
            preview = prepared
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard current == revision else { return }
            issue = error.localizedDescription
        }
    }

    nonisolated static func background<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated, operation: action)
        return try await withTaskCancellationHandler {
            let value = try await task.value
            try Task.checkCancellation()
            return value
        } onCancel: { task.cancel() }
    }

    private func verify(_ source: TopicSelection) async throws {
        do {
            try source.validate(shelves: shelves())
            try await Self.background { try source.verifyOnDisk() }
            try source.validate(shelves: shelves())
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            throw Problem(TopicStatus.stale)
        }
    }

    func generate(using generator: @escaping Generator = TopicEngine.generate) {
        guard let preview, report == nil else { return }
        start(.generating) {
            try await self.verify(preview.selection)
            let result = try await generator(preview)
            try Task.checkCancellation()
            try await self.verify(preview.selection)
            self.report = result
            TopicStatus.log.info("Topic ready, points=\(result.points.count), citations=\(result.citations.count)")
        }
    }

    func original(for item: TopicExcerpt) throws -> String {
        guard let preview, report?.citations.contains(where: { $0.id == item.id && $0.key == item.key }) == true
        else { throw TopicPolicy.stale }
        return try item.original(in: preview.selection)
    }

    func adjust() {
        guard activity == nil else { return }
        report = nil
        notice = nil
        issue = nil
    }

    func output(_ action: @escaping @MainActor (TopicReport) async throws -> String?) {
        guard let preview, let report else { return }
        start(.output) {
            try await self.verify(preview.selection)
            self.notice = try await action(report)
            TopicStatus.log.info("Topic output complete")
        }
    }

    private func start(_ kind: Activity, action: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = kind
        issue = nil
        notice = nil
        operation = Task {
            defer { activity = nil; operation = nil }
            do {
                try await action()
            } catch {
                if Task.isCancelled || error is CancellationError {
                    notice = TopicStatus.stopped
                    TopicStatus.log.info("Topic operation cancelled")
                } else {
                    issue = error.localizedDescription
                    TopicStatus.log.error("Topic operation failed, generating=\(kind == .generating)")
                }
            }
        }
    }

    func cancel() { operation?.cancel() }
}
