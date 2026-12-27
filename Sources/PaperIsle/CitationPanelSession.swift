import Foundation
import Observation
import IsleCore

extension Workspace {
    var canReviewCitations: Bool {
        panel == nil && activeEditorID == nil && writingReader?.writing == nil &&
        SemanticScopeStamp.ready(self)
    }

    func showCitationReview() {
        guard canReviewCitations else { return }
        panel = .citationReview
    }
}

struct CitationPanelStamp: Equatable {
    private let directory: SemanticScopeStamp
    let checked: Set<EntryKey>
    let ready: Bool

    @MainActor init(_ model: Workspace) {
        directory = SemanticScopeStamp(model)
        checked = model.checked
        if case .citationReview = model.panel {
            ready = SemanticScopeStamp.ready(model) && model.activeEditorID == nil && model.writingReader?.writing == nil
        } else {
            ready = false
        }
    }
}

/// All snapshots, excerpts and checkmarks belong to this presentation.
@MainActor @Observable
final class CitationPanelSession {
    struct Report: Sendable {
        let inspected: Int
        let findings: [CitationFinding]
    }

    private enum Output: Sendable {
        case report(Report)
        case preview(CitationUpdate)
        case editor(CitationHandoff.Verified)
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    private var request: UUID?
    private(set) var stamp: CitationPanelStamp?
    private(set) var report: Report?
    private(set) var chosen = Set<CitationLink.ID>()
    private(set) var preview: CitationUpdate?
    private(set) var issue: String?
    var busy: Bool { request != nil }

    deinit { task?.cancel() }

    func clear() {
        request = nil
        task?.cancel()
        task = nil
        stamp = nil
        report = nil
        preview = nil
        chosen.removeAll()
        issue = nil
    }

    func invalidateIfNeeded(_ current: CitationPanelStamp) {
        guard let stamp, stamp != current else { return }
        clear()
        issue = CitationUI.stale
    }

    func start(_ model: Workspace) {
        clear()
        let scope = CitationPanelStamp(model)
        guard scope.ready else { issue = CitationUI.unavailable; return }
        stamp = scope
        let selection = SemanticPanelSession.capture(model)
        perform(model, scope: scope) {
            let index = try CitationIndex(selection: selection, checked: scope.checked.isEmpty ? nil : scope.checked)
            return .report(Report(inspected: index.inspected, findings: try CitationReview.run(index)))
        }
    }

    func allows(_ item: CitationFinding) -> Bool {
        !busy && preview == nil && item.canPropose && (chosen.isEmpty || chosen.first?.note == item.id.note)
    }

    func mark(_ id: CitationLink.ID, included: Bool, in model: Workspace) {
        invalidateIfNeeded(CitationPanelStamp(model))
        guard let item = report?.findings.first(where: { $0.id == id }), allows(item) else { return }
        if included { chosen.insert(id) } else { chosen.remove(id) }
        issue = nil
    }

    func prepare(_ model: Workspace) {
        let scope = CitationPanelStamp(model)
        invalidateIfNeeded(scope)
        guard let report, stamp == scope, scope.ready, preview == nil, !busy, !chosen.isEmpty else { return }
        let items = report.findings.filter { chosen.contains($0.id) }
        guard items.count == chosen.count else { clear(); issue = CitationUI.stale; return }
        let selection = SemanticPanelSession.capture(model)
        perform(model, scope: scope) { .preview(try CitationUpdate(chosen: items, selection: selection)) }
    }

    func confirm(_ model: Workspace) {
        let scope = CitationPanelStamp(model)
        invalidateIfNeeded(scope)
        guard !busy, let preview, stamp == scope, scope.ready else { return }
        do {
            let handoff = try CitationHandoff(preview, in: model)
            perform(model, scope: scope) {
                .editor(try handoff.verify())
            }
        } catch {
            clear()
            issue = (error as? Problem)?.message == CitationPolicy.stale.message ? CitationUI.stale : CitationHandoff.blocked.message
        }
    }

    func returnToReport(_ model: Workspace) {
        invalidateIfNeeded(CitationPanelStamp(model))
        guard !busy else { return }
        preview = nil
        issue = nil
    }

    private func perform(_ model: Workspace, scope: CitationPanelStamp,
                         operation: @escaping @Sendable () throws -> Output) {
        let id = UUID()
        request = id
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
                let output = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                   onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self, let model, self.request == id else { return }
                self.invalidateIfNeeded(CitationPanelStamp(model))
                guard self.stamp == scope else { return }
                switch output {
                case .report(let value): self.report = value
                case .preview(let value): self.preview = value
                case .editor(let handoff):
                    try handoff.open(in: model)
                    self.clear()
                }
            } catch {
                guard let self, let model, self.request == id else { return }
                self.invalidateIfNeeded(CitationPanelStamp(model))
                guard self.stamp == scope else { return }
                // Never expose file paths, source text or raw system errors.
                switch (error as? Problem)?.message {
                case CitationPolicy.oversized.message: self.issue = CitationPolicy.oversized.message
                case CitationPolicy.stale.message: self.clear(); self.issue = CitationUI.stale
                case CitationHandoff.blocked.message: self.clear(); self.issue = CitationHandoff.blocked.message
                case MarkdownPolicy.limit.message: self.issue = MarkdownPolicy.limit.message
                default: self.issue = self.report == nil ? CitationUI.failed : CitationUI.cannotPreview
                }
            }
        }
    }
}
