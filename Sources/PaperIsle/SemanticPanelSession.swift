import Foundation
import Observation
import IsleCore

/// This stamp is transient. UI state and request logs must not persist the
/// catalogue query, mount paths, excerpts or local model output.
struct SemanticScopeStamp: Equatable {
    private struct Mount: Equatable {
        let id: UUID
        let revision: UUID
        let root: URL
        let mode: AccessMode
    }

    private let mounts: [Mount]
    private let scope: Scope
    private let surface: BrowserSurface
    private let recentLibrary: UUID?
    private let recentKeys: [EntryKey]?
    private let favorites: Set<EntryKey>?
    private let catalogue: UUID
    private let recognition: UUID
    private let query: String
    private let filters: LibraryFilter
    private let available: Bool

    @MainActor init(_ model: Workspace) {
        mounts = model.shelves.map { Mount(id: $0.id, revision: $0.library.revision,
                                           root: $0.library.root, mode: $0.mode) }
        scope = model.scope
        surface = model.surface
        recentLibrary = model.recentLibraryID
        // Removing one visit can update the recent pane without restarting
        // the catalogue query, whose scope is still all documents.
        recentKeys = surface == .recent ? model.recentVisits.map(\.key) : nil
        favorites = scope == .saved ? model.local.favorites : nil
        catalogue = model.selection.search.generation
        recognition = model.recognition.generation
        query = model.query
        filters = model.filters
        available = Self.ready(model)
    }

    @MainActor static func ready(_ model: Workspace) -> Bool {
        !model.busySearching && !model.inProgress && model.queryIssue == nil && !model.recognition.loading
    }
}

extension Workspace {
    /// Revalidate at invocation. Menu construction must not scan the entire
    /// result list for every visible document, and an old menu can outlive a
    /// refresh that retained the document key.
    func beginSimilarity(_ entry: Entry, preview: FolderPreview? = nil) {
        guard panel == nil, activeEditorID == nil, SemanticScopeStamp.ready(self),
              preview == nil || folderArticle(entry, preview: preview) != nil,
              let current = results.first(where: { $0.id == entry.id }),
              ReadingRevision(current) == ReadingRevision(entry),
              current.library.root == entry.library.root,
              current.library.pendingIdentities[current.doc.id] == nil else {
            notify(SemanticPolicy.invalidSeed.message)
            return
        }
        panel = .semanticSearch(current.id)
    }
}

@MainActor @Observable
final class SemanticPanelSession {
    static let unavailable = "当前目录正在更新或筛选条件无效，请稍后重试。"
    static let changed = "文档或检索范围已改变，请重新检索。"
    static let failed = "本机检索未能完成，请重试。"
    static let cannotOpen = "当前编辑尚未结束，暂时无法打开原文。"

    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var stamp: SemanticScopeStamp?
    private(set) var result: SemanticResults?
    private(set) var issue: String?
    private(set) var busy = false
    private var request: UUID?
    private var intent: SemanticIntent?

    deinit { task?.cancel() }

    func clear() {
        request = nil
        intent = nil
        task?.cancel()
        task = nil
        stamp = nil
        result = nil
        issue = nil
        busy = false
    }

    func invalidateIfNeeded(_ current: SemanticScopeStamp) {
        guard let stamp, stamp != current else { return }
        clear()
        issue = Self.changed
    }

    static func capture(_ model: Workspace) -> SemanticSelection {
        SemanticSelection(shelves: model.shelves, state: model.local, scope: model.scope,
                          query: model.query, filter: model.filters, surface: model.surface,
                          recentLibrary: model.recentLibraryID, relevance: model.relevance,
                          recognized: model.recognition.index)
    }

    private static func permits(_ intent: SemanticIntent, in panel: Panel?) -> Bool {
        guard case .semanticSearch(let seed) = panel else { return false }
        switch intent.source {
        case .sentence: return seed == nil
        case .similar(let key): return seed == key
        }
    }

    func open(_ key: EntryKey, in model: Workspace) {
        guard !busy, let intent, let captured = stamp, let hit = result?.hits.first(where: { $0.id == key }) else { return }
        guard captured == SemanticScopeStamp(model), Self.permits(intent, in: model.panel) else {
            clear()
            issue = Self.changed
            return
        }
        guard model.canSwitchEditor, model.activeEditorID == nil, model.writingReader?.writing == nil else {
            issue = Self.cannotOpen
            return
        }
        let selection = Self.capture(model)
        let id = UUID()
        request = id
        busy = true
        issue = nil
        let job = Task.detached(priority: .userInitiated) {
            try SemanticDestination.resolve(hit, selection: selection, intent: intent)
        }
        task = Task { [weak self, weak model] in
            defer {
                if self?.request == id {
                    self?.busy = false
                    self?.task = nil
                }
            }
            do {
                let target = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                   onCancel: { job.cancel() })
                try Task.checkCancellation()
                guard let self, let model, self.request == id else { return }
                guard captured == SemanticScopeStamp(model), Self.permits(intent, in: model.panel),
                      model.canSwitchEditor, model.activeEditorID == nil, model.writingReader?.writing == nil,
                      let entry = model.results.first(where: { $0.id == key }),
                      entry.library.root == hit.source.root, ReadingRevision(entry) == target.revision
                else { throw SemanticDestination.stale }
                self.clear()
                model.panel = nil
                model.choose(key)
                model.clippingTarget = target
            } catch {
                guard self?.request == id else { return }
                self?.issue = (error as? Problem)?.message == SemanticDestination.ambiguous.message
                    ? SemanticDestination.ambiguous.message : SemanticDestination.stale.message
            }
        }
    }

    func start(_ model: Workspace, intent: SemanticIntent,
               makeEncoder: @escaping @Sendable () -> SemanticEncoder = { SemanticEncoder() }) {
        clear()
        guard SemanticScopeStamp.ready(model) else { issue = Self.unavailable; return }
        let captured = SemanticScopeStamp(model)
        self.intent = intent
        let selection = Self.capture(model)
        let id = UUID()
        request = id
        stamp = captured
        busy = true
        task = Task { [weak self, weak model] in
            guard let model, self?.request == id else { return }
            defer {
                if self?.request == id {
                    self?.busy = false
                    self?.task = nil
                }
            }
            do {
                let results = try await SemanticResults.run(selection: selection, intent: intent,
                                                             makeEncoder: makeEncoder) {
                    self?.request == id && captured == SemanticScopeStamp(model)
                }
                guard self?.request == id else { return }
                self?.invalidateIfNeeded(SemanticScopeStamp(model))
                if self?.request == id { self?.result = results }
            } catch is CancellationError {
                if self?.request == id { self?.invalidateIfNeeded(SemanticScopeStamp(model)) }
            } catch {
                if self?.request == id { self?.issue = (error as? Problem)?.message ?? Self.failed }
            }
        }
    }
}
