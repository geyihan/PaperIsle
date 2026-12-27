import Foundation
import IsleCore
import OSLog

/// A preview tied to one source edition and the ledger snapshot used for review.
/// The caller must still recheck the task, source and ledger before saving.
struct MeetingCheckboxPatch: Sendable {
    private typealias Locator = MeetingActionLocator
    private typealias Rule = MeetingActionLedgerPolicy
    let body: String
    let anchors: [UUID: MeetingActionAnchor]
    let before: String
    let after: String

    init(body: String, binding: MeetingActionBinding, ledger: MeetingActionLedger, desiredChecked: Bool) throws {
        try Task.checkCancellation()
        try binding.validate()
        guard binding.state == .bound, binding.reviewIdentity != nil, ledger[binding.id] == binding,
              !body.isEmpty, body.utf8.count <= Policy.maxRecord else { throw Rule.stale }

        let bindings = ledger.rows.filter { $0.key == binding.key }
        let rows = try Locator.parse(body)
        let matches = try Locator.resolve(bindings.map(\.anchor), in: rows)
        guard let index = bindings.firstIndex(of: binding), case .exact(let target) = matches[index],
              target.checked != desiredChecked,
              let item = try ChecklistParser.tasks(in: body).first(where: { $0.markerRange == target.markerRange }),
              item.lineNumber == target.id, item.checked == target.checked else { throw Rule.stale }

        let updated = try item.toggled(in: body)
        let refreshed = try Locator.parse(updated)
        guard let edition = refreshed.first?.anchor.bodyDigest else { throw Rule.stale }
        // Reopening can return to an older edition whose positions are still claimed.
        let occupied = Set(bindings.filter { $0.anchor.bodyDigest == edition }.map(\.anchor.lineNumber))
        var replacements = [UUID: MeetingActionAnchor]()
        for (node, match) in zip(bindings, matches) where node.anchor.bodyDigest == binding.anchor.bodyDigest {
            try Task.checkCancellation()
            guard case .exact(let old) = match, let new = refreshed.first(where: { $0.id == old.id }),
                  new.markerRange == old.markerRange, new.anchor.titleDigest == old.anchor.titleDigest,
                  new.checked == (node.id == binding.id ? desiredChecked : old.checked) else { throw Rule.stale }
            guard !occupied.contains(new.id) else { throw Rule.duplicate }
            // Even reserved neighbors need fresh context after a single marker changes.
            replacements[node.id] = new.anchor
        }
        try ledger.check()
        self.body = updated
        anchors = replacements
        before = Self.line(in: body, at: target.markerRange)
        after = Self.line(in: updated, at: target.markerRange)
        MeetingPolicy.log.debug("Prepared one meeting checkbox preview")
    }

    private static func line(in body: String, at marker: NSRange) -> String {
        let source = body as NSString
        var start = Int.zero, end = Int.zero
        source.getLineStart(&start, end: nil, contentsEnd: &end, for: marker)
        return source.substring(with: NSRange(start..<end))
    }
}
