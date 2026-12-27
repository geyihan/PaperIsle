import Foundation
import IsleCore

enum CloseoutCompletionResult: Equatable, Sendable {
    case verified, unknown
}

/// Only the native project change is encoded. The proof, report, note and
/// project associations stay inside this process even on an uncertain result.
struct CloseoutCompletionProposal: Identifiable, Sendable {
    let id = UUID()
    let change: ProjectChange
    let proof: CloseoutCompletionProof

    @MainActor static func prepare(source: CloseoutSource, saved: CloseoutSession.Saved,
                                   in model: Workspace) async throws -> Self {
        try Task.checkCancellation()
        let store = model.plans
        let proof = try await CloseoutCompletionProof(source: source, saved: saved, model: model)
        try await proof.preflight(in: model)
        guard let catalog = store.catalog, let project = catalog.projects.first(where: { $0.id == source.project })
        else { throw CloseoutUI.completionBlocked }
        let scope = store.preferences.workScope, items = store.items
        let change = try await MaterialReviewPage.background {
            let path = try OmniSafety.ancestry(project.id, in: catalog, scope: scope)
            let exit = try ProjectExit(project: project, items: items, catalog: catalog, closeout: true)
            let change = try ProjectChange(project, kind: .complete, folders: path, exit: exit)
            // A valid, very large project can exceed the host's input limit.
            _ = try OmniAutomation.Clock.encode(change, limitError: CloseoutUI.completionBlocked)
            return change
        }
        try proof.check(model)
        return Self(change: change, proof: proof)
    }
}

struct CloseoutCompletionProof: Sendable {
    private let source: CloseoutSource
    private let saved: CloseoutSession.Saved
    private let shelves: [Shelf]
    private let access: MaterialReviewStamp
    private let meetings: CloseoutCompletionMeetings
    var project: String { source.project }
    var version: UUID { source.version }

    @MainActor fileprivate init(source: CloseoutSource, saved: CloseoutSession.Saved, model: Workspace) async throws {
        let store = model.plans
        try CloseoutSource.access(model, version: source.version, permit: source.permit)
        guard let catalog = store.catalog, let lastSync = store.lastSync,
              source.context.kind == .project, source.key.document == saved.document.id,
              source.key.library == source.destination.id, source.version == store.generation,
              source.stamp.links != nil, SOPRun.validID(source.project)
        else { throw CloseoutUI.completionBlocked }
        self.source = source
        self.saved = saved
        self.shelves = model.shelves
        self.access = MaterialReviewStamp(model, customer: nil)
        let items = store.items, links = store.taskLinks.items, work = store.preferences.workScope
        meetings = try await MaterialReviewPage.background {
            try CloseoutCompletionMeetings(project: source.project, items: items, links: links,
                                           work: work, catalog: catalog, lastSync: lastSync)
        }
    }

    @MainActor private func checkWindow(_ model: Workspace) throws {
        try Task.checkCancellation()
        let store = model.plans
        guard access.ready, access.enabled, access == MaterialReviewStamp(model, customer: nil),
              !model.taskTransfer.busy, model.taskLinks.issue == nil, model.writingReader?.writing == nil,
              store.reportHome == source.home, store.projectDocuments[project]?.contains(source.key) == true,
              let entry = model.materialEntry(source.key), entry.doc == saved.document,
              entry.doc.title.utf8.elementsEqual(saved.document.title.utf8),
              entry.doc.body.utf8.elementsEqual(saved.document.body.utf8)
        else { throw CloseoutUI.completionBlocked }
    }

    @MainActor func check(_ model: Workspace) throws {
        try checkWindow(model)
        _ = try source.check(model, saved: saved.revision)
    }

    /// Only called on the serial automation lane. Finish disk reads and
    /// release their locks before consulting unsaved edits on the main actor.
    func checkBeforeDispatch(in model: Workspace) throws {
        guard !Thread.isMainThread else { throw CloseoutUI.completionBlocked }
        try verifyFiles()
        try DispatchQueue.main.sync {
            try MainActor.assumeIsolated {
                try checkWindow(model)
                _ = try source.checkLocalState(model, saved: saved.revision)
            }
        }
        try access.checkAccess(WorkspaceFiles(home: source.home))
    }

    @MainActor func preflight(in model: Workspace) async throws {
        try check(model)
        try await MaterialReviewPage.background {
            // Once ProjectChange owns the write lease its own marker is
            // expected. The lease itself checks for competing reservations.
            guard try OmniWriteCheckpoint(home: source.home).pending() == nil else {
                throw CloseoutUI.completionPending
            }
            try verifyFiles()
        }
        try check(model)
    }

    /// Also runs on the serial automation queue immediately before each
    /// dispatch. A revoked mount must be rejected before reading its notes.
    func verifyFiles() throws {
        guard source.permit.current else { throw CloseoutUI.completionBlocked }
        let files = WorkspaceFiles(home: source.home)
        try access.checkAccess(files)
        try source.verifyFiles(shelves: shelves, note: saved.document)
        let run = try SOPJournal(home: source.home).read().run
        guard run?.pending == nil, run?.project != project || run?.complete == true,
              try AwaitJournal(home: source.home).read().pending == nil else {
            throw CloseoutUI.completionPending
        }
        try meetings.verify(home: source.home)
        try access.checkAccess(files)
    }
}
