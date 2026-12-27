import Foundation
import IsleCore
import OSLog

/// One preview belongs to one note. It holds no writer or file handle.
/// A caller must confirm the current on-disk snapshots before opening a draft.
struct CitationUpdate: Sendable {
    struct Change: Identifiable, Sendable {
        let finding: CitationFinding
        let header: String
        let after: String
        let updatedRange: NSRange
        var id: CitationLink.ID { finding.id }
        var before: String { finding.link.citation.markdown }
    }

    private enum Rule {
        static let ineligible = Problem("请选择同一篇可编辑笔记中可逐条确认的引文。")
        static let duplicate = Problem("引文重复或位置重叠，请重新核对。")
    }

    let note: CitationDocument
    let changes: [Change]
    let body: String

    init(chosen: [CitationFinding], selection: SemanticSelection) throws {
        try Task.checkCancellation()
        guard let first = chosen.first, chosen.count <= CitationPolicy.maxCitations,
              chosen.allSatisfy({ $0.canPropose && $0.id.note == first.id.note }) else { throw Rule.ineligible }
        guard Set(chosen.map(\.id)).count == chosen.count else { throw Rule.duplicate }

        // Re-scan the entire note, including the paragraphs around each
        // selection. Never apply positions or replacement text supplied by UI.
        let index = try CitationIndex(selection: selection, checked: [first.id.note])
        let reviewed = try CitationReview.run(index)
        var current = [CitationLink.ID: CitationFinding]()
        var numbers = [Int: Int]()
        for finding in reviewed {
            guard current.updateValue(finding, forKey: finding.id) == nil else { throw Rule.duplicate }
            if case .topic(let number, _, _, _, _) = finding.link.citation.kind {
                numbers[number, default: 0] += 1
            }
        }
        guard let owner = current[first.id]?.link.note, owner.stable, owner.entry.mode.writable,
              first.link.note.matches(owner.entry) else { throw CitationPolicy.stale }
        let original = owner.entry.doc.body
        let text = original as NSString
        var result = ""
        var edits = [Change]()
        var ordinary = OrdinaryCitationReview()
        var cursor = 0
        for old in chosen.sorted(by: { $0.id.location < $1.id.location }) {
            try Task.checkCancellation()
            guard var fresh = current[old.id] else { throw CitationPolicy.stale }
            if case .clipping = fresh.link.citation.kind, let passage = old.passage {
                fresh = try ordinary.propose(fresh, text: passage.text, confirmedBody: old.confirmedBody)
            }
            guard fresh.canPropose,
                  old.link.note.matches(owner.entry),
                  old.link.citation == fresh.link.citation,
                  case .available(let prior) = old.link.resolution,
                  case .available(let source) = fresh.link.resolution,
                  prior.matches(source.entry),
                  let previous = old.passage, let replacement = fresh.passage,
                  previous == replacement, previous.text.utf8.elementsEqual(replacement.text.utf8)
            else { throw CitationPolicy.stale }
            let citation = fresh.link.citation
            let header: String
            switch citation.kind {
            case .topic(let number, _, _, _, _):
                guard numbers[number] == 1 else { throw Rule.duplicate }
                header = citation.attribution
            case .clipping:
                header = try OrdinaryCitationReview.header(citation, replacement)
            }
            try MarkdownPolicy.check(citation.range, in: original)
            guard citation.range.location >= cursor, citation.range.length > 0,
                  text.substring(with: citation.range).utf8.elementsEqual(citation.markdown.utf8)
            else { throw Rule.duplicate }
            try MarkdownPolicy.check(citation.headerRange, in: original)
            guard citation.headerRange.location >= cursor, NSMaxRange(citation.headerRange) <= citation.range.location,
                  text.substring(with: citation.headerRange).utf8.elementsEqual(citation.attribution.utf8)
            else { throw Rule.duplicate }
            let rendered = ClippingMarkdown.lines(replacement.text, prefix: MarkdownFormat.quote.rawValue)
                .replacingOccurrences(of: ClippingMarkdown.Format.newline, with: citation.newline)
            let unchanged = text.substring(with: NSRange(cursor..<citation.headerRange.location)) + header
                + text.substring(with: NSRange(NSMaxRange(citation.headerRange)..<citation.range.location))
            guard result.utf8.count + unchanged.utf8.count + rendered.utf8.count <= Policy.maxRecord
            else { throw MarkdownPolicy.limit }
            result.append(unchanged)
            let range = NSRange(location: result.utf16.count, length: rendered.utf16.count)
            result.append(rendered)
            edits.append(Change(finding: fresh, header: header, after: rendered, updatedRange: range))
            cursor = NSMaxRange(citation.range)
        }
        result.append(text.substring(from: cursor))
        try MarkdownPolicy.validate(result)
        try Self.check(result, index: index, edits: edits)
        try Task.checkCancellation()
        note = owner
        changes = edits
        body = result
        Policy.logger.debug("Prepared citation preview, changes \(edits.count, privacy: .public)")
    }

    /// Re-parsing catches broken boundaries and any unintended change in
    /// the attribution, quoting grammar or number of recognized passages.
    private static func check(_ body: String, index: CitationIndex, edits: [Change]) throws {
        let parsed = try CitationScanner.scan(body)
        guard parsed.count == index.links.count else { throw CitationPolicy.stale }
        var changes = edits.makeIterator()
        var next = changes.next()
        for (link, updated) in zip(index.links, parsed) {
            let original = link.citation
            guard updated.source == original.source, updated.newline == original.newline else { throw CitationPolicy.stale }
            if let change = next, change.id == link.id {
                try MarkdownPolicy.check(change.updatedRange, in: body)
                guard updated.range == change.updatedRange,
                      updated.attribution.utf8.elementsEqual(change.header.utf8),
                      updated.markdown.utf8.elementsEqual(change.after.utf8),
                      let passage = change.finding.passage, updated.quote.utf8.elementsEqual(passage.text.utf8)
                else { throw CitationPolicy.stale }
                next = changes.next()
            } else if updated.kind != original.kind || !updated.attribution.utf8.elementsEqual(original.attribution.utf8)
                        || !updated.markdown.utf8.elementsEqual(original.markdown.utf8) {
                throw CitationPolicy.stale
            }
        }
        guard next == nil else { throw CitationPolicy.stale }
    }
}
