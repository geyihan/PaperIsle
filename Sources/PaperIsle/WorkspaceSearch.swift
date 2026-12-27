import Foundation
import OSLog
import IsleCore

extension Workspace {
    func recognitionDidChange() {
        objectWillChange.send()
        // OCR updates the text layer without changing the library revision.
        if query.clean.isEmpty {
            guard case .smart = scope else { return }
        }
        search(refreshRecognition: true)
    }

    func search(prefer: EntryKey? = nil, delay: Bool = false, afterInlineEdit: Bool = false,
                restoring page: BrowsePage? = nil, refreshRecognition: Bool = false) {
        selection.materialResult = nil
        let data = shelves, scope = scope, raw = query, ranked = relevance
        let request = FolderBrowseRequest(surface: surface, scope: scope, query: raw, filter: filters, state: local)
        if !request.layered, selection.article != nil {
            selection.browsing = true
            selection.focus = false
        }
        let session = selection.search
        let pending = refreshRecognition ? session.pendingIntent : nil
        let intent = pending ?? .init(preferred: prefer ?? current, afterInlineEdit: afterInlineEdit, restoring: page)
        selection.queryIssue = nil
        session.begin(intent, preservingSubmit: pending != nil) { [weak self, weak session] id in
            if delay { try? await Task.sleep(nanoseconds: Desktop.queryDelay) }
            guard let self, let session, !Task.isCancelled, session.isCurrent(id) else { return }
            let parsed: AdvancedQuery
            do {
                if !raw.isEmpty || request.filter != LibraryFilter() { try validateSearchScope(scope) }
                parsed = try AdvancedQuery(raw)
            } catch {
                selection.reject(error)
                Desktop.log.info("Rejected invalid search conditions")
                return
            }

            // A provisional native-only match must never consume a pending Return.
            if recognition.loading, let worker = recognition.worker {
                if !parsed.isEmpty { await worker.value }
                else if case .smart = scope { await worker.value }
                guard !Task.isCancelled, session.isCurrent(id) else { return }
            }
            let recognized = recognition.index
            let database = selection.database
            let task = Task.detached(priority: .userInitiated) {
                var candidates: Set<EntryKey>?
                var status: IndexStatus?
                if let term = parsed.indexTerm {
                    do {
                        candidates = try await database.matching(term, in: data)
                        status = .ready
                    } catch {
                        status = .fallback
                        if !Task.isCancelled { Desktop.log.error("Falling back to in-memory search") }
                    }
                }
                let result = Catalogue.evaluate(shelves: data, state: request.state, scope: scope, query: parsed,
                                                filter: request.filter, candidates: candidates, relevance: ranked,
                                                recognized: recognized)
                return (result, status)
            }
            let (result, status) = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, session.isCurrent(id) else { return }
            if let status { selection.indexStatus = status }
            let lostReader = selection.accept(result, layered: request.layered, intent: intent)
            let submit = session.finish(id)
            if !parsed.isEmpty { Desktop.log.info("Completed search, results: \(result.entries.count, privacy: .public)") }
            if request.layered {
                Desktop.log.info("Loaded immediate folder level, articles: \(result.entries.count, privacy: .public)")
            }
            if lostReader, let page = intent.restoring, let fallback = trailStop {
                browseTrail.recover(page, with: fallback)
            }
            if submit, panel == nil, activeEditorID == nil, browsing, let first = result.entries.first {
                choose(first.id)
            }
        }
    }
}
