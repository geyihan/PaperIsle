import Foundation
import IsleCore
import IsleStorage

struct MaterialReviewDiff: Sendable {
    struct Line: Sendable {
        let number: Int
        let text: String?
    }

    let titleChanged: Bool
    let bodyChanged: Bool
    let sourcesChanged: Bool
    let detailed: Bool
    private(set) var removed = [Line]()
    private(set) var inserted = [Line]()

    init(before: MaterialReviewJournal.Record, current: MaterialVersion, entry: Entry) {
        let old = before.version
        titleChanged = old.title != current.title
        bodyChanged = old.body != current.body
        sourcesChanged = old.sources != current.sources
        guard bodyChanged, let prior = old.lines, let next = current.lines, prior != next,
              let text = MaterialVersion.split(entry.doc.body), text.count == next.count else {
            detailed = false
            return
        }
        detailed = true
        let previous = entry.mode == .local ? before.text.flatMap(MaterialVersion.split) : nil
        let delta = next.difference(from: prior)
        for case let .remove(offset, _, _) in delta.removals {
            removed.append(Line(number: offset + 1, text: previous?.count == prior.count ? previous?[offset] : nil))
        }
        for case let .insert(offset, _, _) in delta.insertions {
            inserted.append(Line(number: offset + 1, text: text[offset]))
        }
    }
}

extension MaterialReviewSession {
    enum Decision: Sendable {
        case confirm(MaterialReviewIndex.Link, keepText: Bool)
        case stop(MaterialReviewIndex.Link)
        case clear
    }

    static func verifyDisk(_ expected: Entry) throws {
        try Task.checkCancellation()
        guard let disk = try? LibraryStore.loadSelection(at: expected.library.root, ids: [expected.doc.id],
            expectedLibraryID: expected.library.id),
              disk.id == expected.id.library, disk.documents.count == 1, let doc = disk.documents.first,
              CitationDocument(entry: expected).matches(Entry(library: disk, mode: expected.mode, doc: doc))
        else { throw Rule.stale }
    }

    @MainActor func check(_ entry: Entry, in model: Workspace) throws {
        try check(model)
        guard !stamp.blocked.contains(entry.id.library),
              let latest = model.materialEntry(entry.id), CitationDocument(entry: entry).matches(latest)
        else { throw Rule.stale }
    }

    @MainActor func save(_ decision: Decision, in model: Workspace) async throws {
        try check(model)
        let change: MaterialReviewJournal.Change
        var expected: Entry?
        switch decision {
        case .confirm(let link, let keep):
            guard let row = page.rows.first(where: { $0.id == link }),
                  row.state == .changed || row.state == .untracked || row.state == .current,
                  let entry = page.index.entries[link.key] else { throw Rule.stale }
            change = .confirm(link, entry, keepText: keep)
            expected = entry
        case .stop(let link):
            guard let baseline = page.rows.first(where: { $0.id == link })?.baseline else { throw Rule.stale }
            change = .remove(baseline.key)
        case .clear: change = .clear
        }
        let data = try await MaterialReviewPage.background { [expected] in
            let data = try page.journal.prepare(change)
            if let expected { try Self.verifyDisk(expected) }
            return data
        }
        // The plan and link writers share this directory lock. Check both
        // revisions inside it before publishing an acknowledgement or deletion.
        try page.journal.publish(data, home: model.files.home) {
            if let expected { try check(expected, in: model) }
            else { try check(model) }
        }
    }

    @MainActor func reveal(_ link: MaterialReviewIndex.Link, in model: Workspace) async throws {
        guard let entry = page.index.entries[link.key],
              page.index.byOwner[link.owner]?.contains(link) == true else { throw Rule.stale }
        try check(entry, in: model)
        try await MaterialReviewPage.background { try Self.verifyDisk(entry) }
        try check(entry, in: model)
        let task = page.index.task(link.owner)
        if link.role == .primary, let task {
            try model.revealPlan(task)
        } else {
            let anchor = task?.materials?.first(where: { $0.key == link.key })?.anchor
            try model.revealPlan(PlanItem(title: entry.doc.title, key: link.key, anchor: anchor))
        }
    }
}
