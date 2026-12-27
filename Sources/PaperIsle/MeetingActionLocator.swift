import Foundation
import IsleCore

/// Persist only the position and evidence from the selected source edition.
/// A duplicate may have been checked or never selected for binding.
struct MeetingActionAnchor: Codable, Hashable, Sendable {
    let lineNumber: Int
    let bodyDigest: String
    let titleDigest: String
    let contextDigest: String
    let duplicate: Bool

    func validate() throws {
        guard lineNumber > .zero, lineNumber <= PlanPolicy.maxMarkdownLine,
              LibraryFormat.validDigest(bodyDigest), LibraryFormat.validDigest(titleDigest),
              LibraryFormat.validDigest(contextDigest) else { throw MeetingActionPolicy.invalid }
    }
}

enum MeetingActionLocator {
    private typealias Rule = MeetingActionPolicy
    private static let one = 1

    /// The title and UTF-16 marker are transient and belong to this edition only.
    struct Row: Equatable, Identifiable, Sendable {
        let anchor: MeetingActionAnchor
        let title: String
        let checked: Bool
        let markerRange: NSRange
        var id: Int { anchor.lineNumber }

        fileprivate init(anchor: MeetingActionAnchor, item: ChecklistItem) {
            self.anchor = anchor
            title = item.text
            checked = item.checked
            markerRange = item.markerRange
        }
    }

    enum Resolution: Equatable, Sendable {
        case exact(Row)
        case candidate(Row)
        case ambiguous
        case missing
    }

    static func parse(_ body: String) throws -> [Row] {
        try Task.checkCancellation()
        var actions = [(item: ChecklistItem, digest: String)]()
        var seen = Set<String>(), duplicates = Set<String>()
        for item in try ChecklistParser.tasks(in: body) where item.heading == MeetingNotePolicy.actionHeading {
            try Task.checkCancellation()
            guard actions.count < Rule.limit, !item.text.isEmpty,
                  item.text.utf8.count <= Rule.titleLimit * MemoryLayout<Unicode.Scalar>.size,
                  item.text.count <= Rule.titleLimit,
                  item.text.rangeOfCharacter(from: PlanPolicy.singleLine) == nil else { throw Rule.invalid }
            let digest = LibraryFormat.sha(Data(Organization.key(item.text).utf8))
            if !seen.insert(digest).inserted { duplicates.insert(digest) }
            actions.append((item, digest))
        }

        let edition = LibraryFormat.sha(Data(body.utf8))
        let source = body as NSString
        return try actions.map { item, digest in
            try Task.checkCancellation()
            let anchor = MeetingActionAnchor(lineNumber: item.lineNumber, bodyDigest: edition,
                titleDigest: digest, contextDigest: context(around: item.markerRange, in: source),
                duplicate: duplicates.contains(digest))
            return Row(anchor: anchor, item: item)
        }
    }

    /// Pass all bindings of one document and its current parsed rows. The result
    /// follows binding order. A candidate always needs a new explicit confirmation.
    static func resolve(_ anchors: [MeetingActionAnchor], in rows: [Row]) throws -> [Resolution] {
        try Task.checkCancellation()
        guard anchors.count <= MeetingActionLedgerPolicy.maxEntries,
              rows.count <= Rule.limit else { throw Rule.invalid }
        var current = [Int: Row]()
        for row in rows {
            guard row.anchor.bodyDigest == rows.first?.anchor.bodyDigest,
                  current.updateValue(row, forKey: row.id) == nil else { throw Rule.changed }
        }
        for anchor in anchors { try anchor.validate() }
        let previous = Dictionary(grouping: anchors, by: \.titleDigest)
        let present = Dictionary(grouping: rows, by: \.anchor.titleDigest)
        let claims = Dictionary(grouping: anchors, by: { $0 })
        return try anchors.map { anchor in
            try Task.checkCancellation()
            if anchor.bodyDigest == rows.first?.anchor.bodyDigest {
                guard let row = current[anchor.lineNumber], row.anchor == anchor else { return .missing }
                return claims[anchor]?.count == one ? .exact(row) : .ambiguous
            }
            guard let group = present[anchor.titleDigest], let row = group.first else { return .missing }
            guard !anchor.duplicate, !row.anchor.duplicate, group.count == one,
                  previous[anchor.titleDigest]?.count == one else { return .ambiguous }
            return .candidate(row)
        }
    }

    /// Hash the physical line and both neighbors, excluding this checkbox's state.
    /// Only a marker obtained from ChecklistParser on this same string enters here.
    private static func context(around marker: NSRange, in source: NSString) -> String {
        let line = source.lineRange(for: marker)
        var start = line.lowerBound, end = line.upperBound
        if start > .zero {
            start = source.lineRange(for: NSRange(location: start - one, length: .zero)).lowerBound
        }
        if end < source.length {
            end = source.lineRange(for: NSRange(location: end, length: .zero)).upperBound
        }
        let before = source.substring(with: NSRange(start..<marker.lowerBound))
        let after = source.substring(with: NSRange(marker.upperBound..<end))
        return LibraryFormat.sha(Data((before + MeetingPolicy.delimiter + after).utf8))
    }
}
