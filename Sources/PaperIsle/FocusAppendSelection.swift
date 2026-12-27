import Foundation
import Observation
import IsleCore

/// The chooser and its preview share one authorization lifetime. Once it
/// expires, a late worker cannot restore either the labels or the body.
@MainActor @Observable
final class FocusAppendSelection {
    let id = UUID()
    private let owner: ObjectIdentifier
    private let target: FocusMaterialTarget
    private let stamp: MaterialReviewStamp
    private let linksDigest: Data?
    private(set) var entries = [Entry]()
    private(set) var selected: EntryKey?
    private(set) var preview: FocusAppendPreview?
    private(set) var expired = false

    init(model: Workspace, target: FocusMaterialTarget) {
        self.target = target
        owner = ObjectIdentifier(model)
        stamp = MaterialReviewStamp(model, customer: nil)
        linksDigest = target.item.origin == .omniFocus ? model.taskLinks.reportDigest : nil
    }

    // View updates compare only in-memory state. Disk checks run at publication
    // and on archive changes, never on every SwiftUI layout pass.
    func current(in model: Workspace) -> Bool {
        !expired && owner == ObjectIdentifier(model) &&
            stamp == MaterialReviewStamp(model, customer: nil) &&
            (linksDigest == nil || linksDigest == model.taskLinks.reportDigest) &&
            (try? FocusAppendPreview.checkTarget(target, in: model)) != nil
    }

    func invalidate() {
        expired = true
        entries.removeAll()
        selected = nil
        preview = nil
    }

    // Recheck access on the publishing actor after the worker returns. There
    // must be no suspension between this check and exposing cached text.
    func checkPublication(in model: Workspace) throws {
        try Task.checkCancellation()
        do {
            guard current(in: model) else { throw MaterialPolicy.invalid }
            try stamp.checkAccess(model.files)
        } catch {
            invalidate()
            throw error
        }
    }

    func load(in model: Workspace) async throws {
        guard current(in: model) else { throw MaterialPolicy.invalid }
        let result = try await FocusAppendPreview.destinations(in: model, target: target)
        try checkPublication(in: model)
        entries = result
    }

    func select(_ key: EntryKey, text: String, in model: Workspace) async throws {
        guard current(in: model), let entry = entries.first(where: { $0.id == key })
        else { throw MaterialPolicy.invalid }
        selected = key
        preview = nil
        let result = try await FocusAppendPreview(model: model, target: target, entry: entry, text: text)
        try checkPublication(in: model)
        guard selected == key else { throw CancellationError() }
        preview = result
    }

    func monitor(in model: Workspace) async throws {
        do {
            guard current(in: model) else { throw MaterialPolicy.invalid }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [stamp, files = model.files] in try await stamp.monitorAccess(files) }
                group.addTask { [stamp, plans = model.plans] in try await plans.monitorRevision(stamp.version) }
                if linksDigest != nil {
                    group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            if !Task.isCancelled { invalidate() }
            throw error
        }
    }
}
