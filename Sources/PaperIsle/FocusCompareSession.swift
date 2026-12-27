import Foundation
import IsleCore
import OSLog
import Observation
import os

struct FocusComparePair: Sendable {
    static let count = 2
    let left: Entry
    let right: Entry
    let leftQuote: String?
    let rightQuote: String?

    fileprivate init(left: Entry, right: Entry, leftQuote: String?, rightQuote: String?) {
        self.left = left
        self.right = right
        self.leftQuote = leftQuote
        self.rightQuote = rightQuote
    }
}

/// The choice list belongs to one occurrence, workspace and plan revision.
/// Only the two explicitly selected keys are read back from library storage.
@MainActor
struct FocusCompareSession: Identifiable {
    let id = UUID()
    let choices: [EntryKey]
    let target: FocusMaterialTarget
    private let owner: ObjectIdentifier
    private let stamp: MaterialReviewStamp
    private let drafts: DraftStore
    private let linksDigest: Data?
    private let active = OSAllocatedUnfairLock(initialState: true)
    private let checkAccess: @Sendable () throws -> Void
    private let checkArchives: @Sendable () throws -> Void

    init(model: Workspace, target: FocusMaterialTarget) throws {
        try Task.checkCancellation()
        try target.item.validate()
        try target.validate(model)
        let stamp = MaterialReviewStamp(model, customer: nil)
        guard model.writingReader?.writing == nil, let drafts = model.drafts,
              stamp.revisions.count <= CitationPolicy.maxShelves,
              Set(stamp.revisions.map(\.mount.id)).count == stamp.revisions.count else {
            throw MaterialPolicy.invalid
        }
        let remote = target.item.origin == .omniFocus
        if remote {
            var projected = [target.item]
            ExistingTaskLink.project(model.taskLinks.items, onto: &projected)
            guard stamp.enabled, stamp.ready, projected == [target.item],
                  model.taskLinks.issue == nil, !model.taskTransfer.busy else { throw PlanArchivePolicy.stale }
        }
        let choices = target.item.documentKeys.filter { Self.available($0, in: model) }
        guard choices.count >= FocusComparePair.count else { throw MaterialPolicy.invalid }
        self.choices = choices
        self.target = target
        owner = ObjectIdentifier(model)
        self.stamp = stamp
        self.drafts = drafts
        linksDigest = remote ? model.taskLinks.reportDigest : nil
        let permit = remote ? model.omniRefresh.permit : nil
        let plans = model.plans.reviewRevisionCheck()
        let links = remote ? model.taskLinks.reviewRevisionCheck() : nil
        let active = self.active
        withObservationTracking {
            _ = model.focusSession?.id
        } onChange: {
            active.withLock { $0 = false }
        }
        checkAccess = { [files = model.files] in
            try Task.checkCancellation()
            guard active.withLock({ $0 }), permit?.current != false else { throw PlanArchivePolicy.stale }
            try stamp.checkAccess(files)
        }
        checkArchives = { [files = model.files] in
            try Task.checkCancellation()
            guard active.withLock({ $0 }), permit?.current != false else { throw PlanArchivePolicy.stale }
            try plans()
            try links?()
            try drafts.verifyArchiveSnapshot(in: files.home)
            try stamp.checkAccess(files)
            try Task.checkCancellation()
            guard active.withLock({ $0 }), permit?.current != false else { throw PlanArchivePolicy.stale }
        }
    }

    private static func available(_ key: EntryKey, in model: Workspace) -> Bool {
        guard model.markdownNotices[key.library] == nil, let entry = model.materialEntry(key),
              entry.library.root.isFileURL, CitationDocument(entry: entry).stable,
              let drafts = model.drafts,
              !drafts.items.contains(where: { $0.libraryID == key.library && $0.documentID == key.document })
        else { return false }
        if let editor = model.editor(for: key) {
            guard !editor.needsDecision, !editor.pendingInput, !editor.sourceChanged, !editor.closing
            else { return false }
        }
        return true
    }

    // SwiftUI may call this on every layout pass. Keep disk reads off this path.
    func current(in model: Workspace) -> Bool {
        guard active.withLock({ $0 }), owner == ObjectIdentifier(model), (try? target.validate(model)) != nil,
              stamp == MaterialReviewStamp(model, customer: nil), model.writingReader?.writing == nil,
              linksDigest == nil || (!model.taskTransfer.busy && model.taskLinks.issue == nil &&
                                    model.taskLinks.reportDigest == linksDigest) else { return false }
        return choices.allSatisfy { Self.available($0, in: model) }
    }

    func authorize(in model: Workspace) async throws {
        guard current(in: model) else { throw PlanArchivePolicy.stale }
        try await MaterialReviewPage.background(checkArchives)
        guard current(in: model) else { throw PlanArchivePolicy.stale }
    }

    /// Settings can be replaced after the worker's last read, before a file
    /// notification arrives. Keep this check and the UI update on one turn.
    func publishIfCurrent(in model: Workspace, _ publish: () -> Void) throws {
        try Task.checkCancellation()
        do {
            guard current(in: model) else { throw PlanArchivePolicy.stale }
            try checkAccess()
        } catch {
            if !Task.isCancelled { active.withLock { $0 = false } }
            throw error
        }
        try Task.checkCancellation()
        publish()
    }

    func preview(left: EntryKey, right: EntryKey, in model: Workspace) async throws -> FocusComparePair {
        try Task.checkCancellation()
        guard left != right, choices.contains(left), choices.contains(right), current(in: model),
              let first = model.materialEntry(left), let second = model.materialEntry(right)
        else { throw MaterialPolicy.invalid }
        let firstCitation = CitationDocument(entry: first), secondCitation = CitationDocument(entry: second)
        let pair = try await MaterialReviewPage.background { [item = target.item, checkArchives, checkAccess] in
            try checkArchives()
            try BriefingEvidence.verifyMaterials([left: firstCitation, right: secondCitation],
                                                  checkAccess: checkAccess)
            // A historical quote may no longer exist in the authorized edition.
            func quote(_ entry: Entry) -> String? {
                let anchor = item.key == entry.id ? item.anchor :
                    item.materials?.first(where: { $0.key == entry.id })?.anchor
                guard let anchor, ClippingAnchor.locate(anchor, entry: entry,
                    page: ReadingPage(entry: entry, sourceID: anchor.sourceID)) != nil else { return nil }
                return anchor.quote
            }
            let result = FocusComparePair(left: first, right: second,
                                         leftQuote: quote(first), rightQuote: quote(second))
            try checkArchives()
            return result
        }
        guard current(in: model), let a = model.materialEntry(left), let b = model.materialEntry(right),
              firstCitation.matches(a), secondCitation.matches(b) else { throw MaterialPolicy.invalid }
        PlanArchivePolicy.log.info("Verified focus comparison against selected documents")
        return pair
    }

    func monitor(_ model: Workspace) async throws {
        guard current(in: model) else { throw PlanArchivePolicy.stale }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [plans = model.plans, stamp] in try await plans.monitorRevision(stamp.version) }
            group.addTask { [files = model.files, stamp] in try await stamp.monitorAccess(files) }
            if linksDigest != nil {
                group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
            }
            group.addTask { [home = model.files.home, drafts] in
                try await LocalArchiveFile<DraftPolicy>.monitor(home: home, allowMissing: true) {
                    try drafts.verifyArchiveSnapshot(in: home)
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    /// Arm the watchers before the verified read. A file event carries no
    /// authority to open a new path or silently replace either displayed page.
    func display(left: EntryKey, right: EntryKey, in model: Workspace,
                 publish: (FocusComparePair) -> Void) async throws {
        guard left != right, choices.contains(left), choices.contains(right) else { throw MaterialPolicy.invalid }
        try await authorize(in: model)
        let (events, signal) = AsyncStream<Void>.makeStream()
        let unchanged = OSAllocatedUnfairLock(initialState: true)
        var watches = [MarkdownEventStream]()
        defer { watches.forEach { $0.stop() } }
        let libraries = Set([left.library, right.library])
        for revision in stamp.revisions where libraries.contains(revision.mount.id) {
            guard let stream = MarkdownEventStream(root: revision.mount.url, signal: {
                unchanged.withLock { $0 = false }
                signal.finish()
            })
            else { throw MaterialPolicy.invalid }
            watches.append(stream)
        }
        guard libraries.count == watches.count else { throw MaterialPolicy.invalid }
        let pair = try await preview(left: left, right: right, in: model)
        try Task.checkCancellation()
        guard unchanged.withLock({ $0 }) else { throw MaterialPolicy.invalid }
        try publishIfCurrent(in: model) { publish(pair) }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        throw MaterialPolicy.invalid
    }
}
