import Foundation
import CryptoKit
import IsleCore

/// A candidate is never an instruction to save. Its range is valid only on
/// this rendered page and must be captured again before confirmation.
struct LocationReview: Sendable {
    enum State: String, Sendable {
        case exact = "原位置一致", moved = "位置已变化", ambiguous = "存在多个匹配"
        case changed = "原文可能已修改", missing = "未找到原句", unavailable = "来源不可用"
        case replaced = "原件已变化", limited = "候选过多，仅显示部分"
    }
    struct Candidate: Identifiable, Sendable {
        let range: NSRange
        let quote: String
        let context: String
        let locator: String?
        let score: Int
        var id: Int { range.location }
    }
    let state: State
    let candidates: [Candidate]
    let history: String?

    private static func empty(_ state: State) -> Self {
        Self(state: state, candidates: [], history: nil)
    }

    static func inspect(_ clip: Clipping, entry: Entry, location: ClippingLocation? = nil,
                        home: URL? = nil, search: String? = nil) throws -> Self {
        try Task.checkCancellation()
        try clip.validate()
        guard clip.key == entry.id, CitationDocument(entry: entry).stable,
              entry.doc.sources.count <= Policy.maxFiles,
              Set(entry.doc.sources.map(\.id)).count == entry.doc.sources.count else { return empty(.unavailable) }
        if let location {
            try location.validate()
            guard try LocationPolicy.fingerprint(clip) == LocationPolicy.fingerprint(location.target)
            else { throw LocationPolicy.invalid }
        }
        let file = entry.doc.sources.first { $0.id == clip.sourceID }
        guard clip.sourceID == nil || file != nil else { return empty(.unavailable) }
        if search == nil, let pdf = clip.pdfAnchor, pdf.digest != file?.digest { return empty(.replaced) }
        let page = ReadingPage(entry: entry, sourceID: clip.sourceID)
        guard page.sourceID == clip.sourceID, let content = ClippingAnchor.Content(entry, page)
        else { return empty(.unavailable) }
        let needle = search ?? clip.quote
        guard needle.utf8.count <= ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size,
              needle.count <= ClippingPolicy.maxQuote, !needle.clean.isEmpty, needle == needle.clean else { throw LocationPolicy.invalid }
        let old = NSRange(location: clip.offset, length: clip.quote.utf16.count)
        let unchanged = location.map { Data(SHA256.hash(data: Data(page.text.utf8))) == $0.digest }
            ?? (clip.modified == page.entryModified)
        var evidence = location
        var prior: String?

        func candidate(_ range: NSRange) -> Candidate? {
            guard let indices = content.indices(range), content.permits(range) else { return nil }
            let quote = String(page.text[indices])
            guard !quote.clean.isEmpty, quote.utf8.count <= ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size,
                  quote.count <= ClippingPolicy.maxQuote else { return nil }
            guard let context = content.surroundings(range) else { return nil }
            let left = context.before
            let right = context.after
            let strength = zip(left.reversed(), (evidence?.before ?? "").reversed()).prefix { $0 == $1 }.count
                + zip(right, evidence?.after ?? "").prefix { $0 == $1 }.count
            let label = page.location(at: range.location) ?? page.outline.last { $0.id <= range.location }?.label
            return Candidate(range: range, quote: quote, context: String(left) + "〔" + quote + "〕" + String(right),
                             locator: label, score: strength)
        }

        if search == nil {
            if clip.pdfAnchor != nil {
                guard let span = ClippingAnchor.locate(clip, entry: entry, page: page),
                      let hit = candidate(span) else { return empty(.replaced) }
                return Self(state: .exact, candidates: [hit], history: nil)
            }
            if unchanged, file?.attachmentKind != .pdf, let hit = candidate(old), hit.quote.utf8.elementsEqual(needle.utf8) {
                return Self(state: .exact, candidates: [hit], history: nil)
            }
        }

        var ranges = [NSRange]()
        var start = Int.zero
        let limit = LocationPolicy.candidates
        while start < content.text.length && ranges.count <= limit {
            try Task.checkCancellation()
            let span = content.text.range(of: needle, options: .literal, range: NSRange(start..<content.text.length))
            guard span.location != NSNotFound else { break }
            if content.indices(span) != nil, content.permits(span) { ranges.append(span) }
            start = span.location + 1
        }
        if ranges.count == 1, let hit = candidate(ranges[0]) {
            return Self(state: search == nil ? .moved : .changed, candidates: [hit], history: nil)
        }
        if search == nil, evidence == nil, let home,
           let listing = try? DocumentHistory.list(clip.key, at: home) {
            for record in listing.records.prefix(LocationPolicy.historyDepth) {
                try Task.checkCancellation()
                guard let doc = try? DocumentHistory.preview(record, for: clip.key, at: home),
                      doc.modified == clip.modified, doc.id == clip.key.document else { continue }
                let entry = Entry(library: entry.library, mode: entry.mode, doc: doc)
                let historical = ReadingPage(entry: entry, sourceID: clip.sourceID)
                if let found = try? ClippingLocation(clip, in: entry, page: historical, method: .captured) {
                    evidence = found
                    prior = found.before + found.target.quote + found.after
                    break
                }
            }
        }
        var hits = ranges.prefix(limit).compactMap(candidate)
        if !hits.isEmpty {
            hits.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            return Self(state: ranges.count > limit ? .limited : .ambiguous, candidates: hits, history: prior)
        }
        guard search == nil else { return empty(.missing) }

        // A changed sentence within a paragraph is bounded by its surviving
        // neighbours. A guessed position remains a manual choice.
        if let evidence, !evidence.before.clean.isEmpty, !evidence.after.clean.isEmpty {
            let left = content.text.range(of: evidence.before, options: .literal)
            if left.location != NSNotFound {
                let lower = NSMaxRange(left)
                let right = content.text.range(of: evidence.after, options: .literal, range: NSRange(lower..<content.text.length))
                if right.location != NSNotFound, right.location > lower,
                   let hit = candidate(NSRange(lower..<right.location)) { hits.append(hit) }
            }
        }
        if hits.isEmpty {
            for run in page.runs where run.range.length > 0 {
                try Task.checkCancellation()
                guard run.range.length <= ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size,
                      NSLocationInRange(clip.offset, run.range) ||
                      (clip.locator != nil && page.location(at: run.range.location) == clip.locator),
                      let hit = candidate(run.range) else { continue }
                hits.append(hit)
                if hits.count == limit { break }
            }
        }
        try Task.checkCancellation()
        return Self(state: hits.isEmpty ? .missing : .changed, candidates: hits, history: prior)
    }
}
