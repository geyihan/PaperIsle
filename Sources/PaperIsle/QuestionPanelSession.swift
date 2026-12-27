import Foundation
import Observation
import IsleCore

extension Workspace {
    var canAskLibrary: Bool {
        panel == nil && activeEditorID == nil && writingReader?.writing == nil && SemanticScopeStamp.ready(self)
    }

    func showLibraryQuestion() {
        guard canAskLibrary else { return }
        panel = .libraryQuestion
    }
}

struct QuestionPanelStamp: Equatable {
    private let directory: SemanticScopeStamp
    let checked: Set<EntryKey>
    let pendingChange: Bool
    let ready: Bool
    var subset: Set<EntryKey>? { checked.isEmpty ? nil : checked }

    @MainActor init(_ model: Workspace) {
        directory = SemanticScopeStamp(model)
        checked = model.checked
        let selected = model.checked
        let notices = model.markdownNotices
        pendingChange = !notices.isEmpty && model.results.contains { entry in
            notices[entry.id.library] != nil && (selected.isEmpty || selected.contains(entry.id))
        }
        if case .libraryQuestion = model.panel {
            ready = !pendingChange && SemanticScopeStamp.ready(model) &&
                model.activeEditorID == nil && model.writingReader?.writing == nil
        } else {
            ready = false
        }
    }
}

@MainActor @Observable
final class QuestionPanelSession {
    @ObservationIgnored private var task: Task<Void, Never>?
    private var request: UUID?
    private(set) var text = ""
    private(set) var stamp: QuestionPanelStamp?
    private(set) var answer: LibraryAnswer?
    private(set) var issue: String?
    var busy: Bool { request != nil }

    deinit { task?.cancel() }

    func stop() {
        request = nil
        task?.cancel()
        task = nil
        stamp = nil
        answer = nil
        issue = nil
    }

    func close() {
        stop()
        text = ""
    }

    func edit(_ input: String) {
        stop()
        guard LibraryQuestion.acceptsInput(input) else {
            text = ""
            issue = QuestionPolicy.invalid.message
            return
        }
        text = input
    }

    func invalidateIfNeeded(_ current: QuestionPanelStamp) {
        guard let stamp, current != stamp else { return }
        stop()
        issue = QuestionPolicy.stale.message
    }

    func ask(_ model: Workspace) {
        stop()
        let scope = QuestionPanelStamp(model)
        guard scope.ready else {
            issue = scope.pendingChange ? QuestionPolicy.stale.message : QuestionUI.unavailable
            return
        }
        guard scope.checked.count <= QuestionPolicy.maxDocuments else { issue = QuestionPolicy.tooMany.message; return }
        guard let question = try? LibraryQuestion(text) else { issue = QuestionPolicy.invalid.message; return }
        let selection = SemanticPanelSession.capture(model)
        let checked = scope.subset
        perform(in: model, scope: scope) {
            .answer(try LibraryAnswer(question, selection: selection, checked: checked))
        }
    }

    private enum Output: Sendable {
        case answer(LibraryAnswer)
        case target(ClippingTarget, EvidenceOrigin)
    }

    private static func canOpen(_ origin: EvidenceOrigin, in model: Workspace) -> Bool {
        guard model.canSwitchEditor, model.markdownNotices[origin.key.library] == nil,
              let current = model.results.first(where: { $0.id == origin.key }),
              current.library.root == origin.root, current.library.revision == origin.revision,
              current.mode == origin.mode, current.doc.modified == origin.modified,
              CitationDocument(entry: current).stable else { return false }
        if let tab = model.editor(for: origin.key),
           tab.needsDecision || tab.pendingInput || tab.sourceChanged || tab.closing { return false }
        return true
    }

    func open(_ id: EvidencePassage.ID, in model: Workspace) {
        let scope = QuestionPanelStamp(model)
        invalidateIfNeeded(scope)
        guard !busy, scope.ready, stamp == scope, let answer,
              let quote = answer.quotations.first(where: { $0.id == id }) else { return }
        guard Self.canOpen(quote.origin, in: model) else {
            stop()
            issue = QuestionUI.cannotOpen
            return
        }
        let selection = SemanticPanelSession.capture(model)
        let checked = scope.subset
        perform(in: model, scope: scope) {
            let target = try QuestionDestination.resolve(id, answer: answer, selection: selection, checked: checked)
            return .target(target, quote.origin)
        }
    }

    private func perform(in model: Workspace, scope: QuestionPanelStamp,
                         operation: @escaping @Sendable () throws -> Output) {
        let id = UUID()
        request = id
        stamp = scope
        issue = nil
        let worker = Task.detached(priority: .userInitiated) { try operation() }
        task = Task { [weak self, weak model] in
            defer {
                if self?.request == id {
                    self?.request = nil
                    self?.task = nil
                }
            }
            do {
                let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                  onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self, let model, self.request == id else { return }
                self.invalidateIfNeeded(QuestionPanelStamp(model))
                guard self.stamp == scope else { return }
                switch value {
                case .answer(let result): self.answer = result
                case .target(let target, let origin):
                    guard Self.canOpen(origin, in: model) else {
                        self.stop()
                        self.issue = QuestionUI.cannotOpen
                        return
                    }
                    self.close()
                    model.panel = nil
                    model.choose(origin.key)
                    model.clippingTarget = target
                }
            } catch {
                guard let self, let model, self.request == id else { return }
                self.invalidateIfNeeded(QuestionPanelStamp(model))
                guard self.stamp == scope else { return }
                let opening = self.answer != nil
                self.stop()
                self.issue = opening ? QuestionPolicy.stale.message : QuestionPolicy.invalidScope.message
            }
        }
    }
}
