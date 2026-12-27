import Foundation
import Observation
import IsleCore
import OSLog
import os

/// A confirmation owns the exact source edition and the selected text. It
/// never follows a changed task link, another focus session or a new shelf.
@MainActor
final class FocusAppendPreview {
    private static let committed = "Confirmed focus selection appended to linked document"
    private let owner: ObjectIdentifier
    private let target: FocusMaterialTarget
    private let checkArchives: @Sendable () throws -> Void
    private let jotID: UUID
    private let proof: FocusJotSendProof
    private let permit: OmniAutomation.Permit?
    let source: SOPSource
    let patch: FocusAppendPatch
    let text: String
    private var submitted = false

    static func checkTarget(_ target: FocusMaterialTarget, in model: Workspace) throws {
        try Task.checkCancellation()
        try target.validate(model)
        try target.item.validateMaterials()
        guard !model.editors.draftWrites.busy else { throw InlineEdit.busy }
        guard target.item.origin == .omniFocus else { return }
        // The primary document is projected from a separate receipt archive.
        // Reloading that archive alone does not advance the plan generation.
        guard model.companionEnabled, !model.taskTransfer.busy, model.taskLinks.issue == nil,
              let id = target.item.remoteID
        else { throw TaskLinkArchivePolicy.stale }
        let link = model.taskLinks.items.first { $0.remoteID == id }
        guard link?.key == target.item.key, link?.anchor == target.item.anchor
        else { throw TaskLinkArchivePolicy.stale }
    }

    private static func verification(_ target: FocusMaterialTarget, in model: Workspace)
        -> @Sendable () throws -> Void {
        let files = model.files, stamp = MaterialReviewStamp(model, customer: nil)
        let checkPlan = model.plans.reviewRevisionCheck()
        let checkLinks = target.item.origin == .omniFocus ? model.taskLinks.reviewRevisionCheck() : nil
        return {
            try stamp.checkAccess(files)
            try checkPlan()
            try checkLinks?()
        }
    }

    private static func eligible(_ entry: Entry, in model: Workspace) -> Bool {
        entry.mode.writable && CitationDocument(entry: entry).stable &&
            model.markdownNotices[entry.id.library] == nil && model.editor(for: entry.id) == nil
    }

    static func destinations(in model: Workspace, target: FocusMaterialTarget) async throws -> [Entry] {
        try checkTarget(target, in: model)
        let verify = verification(target, in: model), home = model.files.home
        let entries = target.item.documentKeys.compactMap { model.materialEntry($0) }.filter { eligible($0, in: model) }
        let candidates = try await MaterialReviewPage.background {
            try verify()
            let drafts = try DraftStore.load(home: home)
            let result = try entries.compactMap { entry -> (Entry, SOPSource)? in
                try Task.checkCancellation()
                guard !drafts.items.contains(where: {
                    $0.libraryID == entry.id.library && $0.documentID == entry.id.document
                }), let source = try? SOPSource(entry) else { return nil }
                return (entry, source)
            }
            try verify()
            return result
        }
        try checkTarget(target, in: model)
        return candidates.compactMap { entry, source in
            guard eligible(entry, in: model), (try? source.check(model)) != nil else { return nil }
            return entry
        }
    }

    init(model: Workspace, target: FocusMaterialTarget, entry: Entry, text: String) async throws {
        try FocusSendGuard.validate(text)
        try Self.checkTarget(target, in: model)
        guard target.item.documentKeys.contains(entry.id), let live = model.materialEntry(entry.id),
              Self.eligible(live, in: model) else { throw MaterialPolicy.invalid }
        // A reopened selection can contain identical bytes but authorize a
        // different operation. Bind its identity before the first suspension.
        guard let session = model.focusSession, let jot = session.jot,
              jot.belongs(to: session, home: model.files.home), let selection = jot.preview
        else { throw FocusJotPolicy.stale }
        let proof = try jot.sendProof(text)
        let verify = Self.verification(target, in: model), home = model.files.home
        let (original, addition) = try await MaterialReviewPage.background {
            guard CitationDocument(entry: entry).matches(live) else { throw MaterialPolicy.invalid }
            try verify()
            let source = try SOPSource(live)
            try source.verifyDisk(home: home)
            let patch = try FocusAppendPatch(original: source.body, text: text)
            try verify()
            return (source, patch)
        }
        try Self.checkTarget(target, in: model)
        guard model.focusSession?.jot === jot, jot.preview?.id == selection.id else { throw FocusJotPolicy.stale }
        try jot.checkSend(text)
        try original.check(model)
        guard Self.eligible(live, in: model) else { throw InlineEdit.stale }
        source = original
        patch = addition
        self.target = target
        self.text = text
        owner = ObjectIdentifier(model)
        jotID = selection.id
        self.proof = proof
        checkArchives = verify
        permit = target.item.origin == .omniFocus ? model.omniRefresh.permit : nil
    }

    func save(in model: Workspace) async throws {
        guard !submitted, owner == ObjectIdentifier(model) else { throw InlineEdit.stale }
        submitted = true
        try Self.checkTarget(target, in: model)
        try source.check(model)
        guard let live = model.materialEntry(source.key), Self.eligible(live, in: model)
        else { throw InlineEdit.stale }
        guard let session = model.focusSession, let jot = session.jot, jot.preview?.id == jotID,
              jot.belongs(to: session, home: model.files.home) else { throw FocusJotPolicy.stale }
        try jot.checkSend(text)
        let lease = permit != nil ? try OmniWriteCheckpoint(home: model.files.home).acquire() : nil
        defer { withExtendedLifetime(lease) {} }
        guard try lease?.pending() == nil else { throw OmniWritePolicy.pending }

        // The history writer runs detached. Forward a cancelled sheet or a
        // replaced session to the final verification under its archive lock.
        let active = OSAllocatedUnfairLock(initialState: true)
        withObservationTracking {
            _ = model.focusSession?.id
        } onChange: {
            active.withLock { $0 = false }
        }
        try await withTaskCancellationHandler {
            try await model.saveVerifiedBody(patch.body, source: source) {
                [checkArchives, permit, text, source, proof] in
                try checkArchives()
                try proof.checkDisk()
                try FocusSendGuard.check(text, in: source.body)
                guard active.withLock({ $0 }), permit?.current != false else { throw PlanArchivePolicy.stale }
            }
        } onCancel: {
            active.withLock { $0 = false }
        }
        PlanArchivePolicy.log.info("\(Self.committed, privacy: .public)")
    }
}
