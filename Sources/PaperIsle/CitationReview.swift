import Foundation
import IsleCore
import OSLog

/// Evidence describes the current source only. A position in an old note
/// is a hint, never proof of the author’s intent or of a revision history.
struct CitationFinding: Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case matched, moved, possibleChange, ambiguous, missing, incomplete, unavailable, limited
    }
    struct Passage: Equatable, Sendable {
        let sourceID: UUID?
        let position: Int
        let locator: String
        let text: String
        let complete: Bool
    }

    let link: CitationLink
    let state: State
    let passage: Passage?
    let confirmedBody: Bool
    var id: CitationLink.ID { link.id }
    var canPropose: Bool {
        state == .possibleChange && link.canEditNote && passage?.complete == true
    }

    init(_ link: CitationLink, _ state: State, _ passage: Passage? = nil, confirmedBody: Bool = false) {
        self.confirmedBody = confirmedBody
        self.link = link
        self.state = state
        self.passage = passage
    }
}

enum CitationReview {
    private typealias Passage = CitationFinding.Passage
    private enum Rule {
        static let asciiEllipsis = "..."
        static let attachmentLabels = 2
        static let maxOriginBytes = Policy.maxRecord
        static let maxWork = Policy.maxIndexedText
        static let maxPositions = Policy.maxSegments
        static func incomplete(_ text: String) -> Bool {
            let last = text.clean
            return last.hasSuffix(TopicPolicy.ellipsis) || last.hasSuffix(asciiEllipsis)
        }
    }

    /// Group by document to reuse rendered pages and excerpt tables. Release
    /// all of a document's scratch data before inspecting the next one.
    static func run(_ index: CitationIndex) throws -> [CitationFinding] {
        var scratch = CitationCache()
        return try run(index, prior: nil, next: &scratch)
    }

    static func run(_ index: CitationIndex, prior: CitationCache?, next: inout CitationCache) throws -> [CitationFinding] {
        try Task.checkCancellation()
        var remaining = Rule.maxWork
        var fingerprintBudget = Rule.maxWork
        var visited = Set<EntryKey>()
        var findings = [CitationLink.ID: CitationFinding]()
        for item in index.links where visited.insert(item.citation.source).inserted {
            let key = item.citation.source
            let links = index.references(to: key)
            var version: Data?
            if let prior, case .available(let source) = item.resolution, links.allSatisfy({
                if case .available = $0.resolution { return true }
                return false
            }), let digest = try CitationCache.sourceVersion(source.entry, budget: &fingerprintBudget) {
                version = digest
                next.sourceVersions[key] = digest
                if let group = prior.sources[key], group.version == digest, group.cost <= remaining,
                   group.results.count == links.count, group.ids == links.map(\.id),
                   links.allSatisfy({ link in
                       guard let note = index.parsed[link.id.note] else { return false }
                       return prior.notes[link.id.note]?.version == note.version
                   }) {
                    for (link, result) in zip(links, group.results) {
                        findings[link.id] = CitationFinding(link, result.state, result.passage)
                    }
                    next.sources[key] = group
                    next.reused += 1
                    remaining -= group.cost
                    continue
                }
            }
            let budget = remaining
            var review = SourceReview()
            var values = [CitationCache.Result]()
            for link in links {
                try Task.checkCancellation()
                let finding = try review.inspect(link, remaining: &remaining)
                guard findings.updateValue(finding, forKey: link.id) == nil else { throw CitationPolicy.invalid }
                if version != nil { values.append(.init(state: finding.state, passage: finding.passage)) }
            }
            if let version, !values.contains(where: { $0.state == .limited }) {
                next.sources[key] = .init(version: version, ids: links.map(\.id), cost: budget - remaining, results: values)
            }
        }
        try Task.checkCancellation()
        Policy.logger.debug("Reviewed local citations, count \(findings.count, privacy: .public)")
        return try index.links.map { link in
            guard let finding = findings[link.id] else { throw CitationPolicy.invalid }
            return finding
        }
    }

    /// Recompute a single proposal from its captured input at confirmation.
    static func inspect(_ link: CitationLink) throws -> CitationFinding {
        var remaining = Rule.maxWork
        var review = SourceReview()
        return try review.inspect(link, remaining: &remaining)
    }

    private struct SourceReview {
        private var topics = [UUID?: Positions]()
        private var pages = [UUID?: ClippingAnchor.Content]()
        private var invalidTopics = Set<UUID?>()
        private var oversized = Set<UUID?>()

        mutating func inspect(_ link: CitationLink, remaining: inout Int) throws -> CitationFinding {
            try Task.checkCancellation()
            guard case .available(let source) = link.resolution, source.stable,
                  source.id == link.citation.source, source.id != link.note.id else {
                return CitationFinding(link, .unavailable)
            }
            let entry = source.entry
            let sources = entry.doc.sources
            guard sources.count <= Policy.maxFiles, Set(sources.map(\.id)).count == sources.count else {
                return CitationFinding(link, .ambiguous)
            }
            if Rule.incomplete(link.citation.quote) { return CitationFinding(link, .incomplete) }
            switch link.citation.kind {
            case let .topic(_, _, title, origin, locator):
                let body = origin == TopicReport.Format.note
                let candidates = sources.filter { $0.name == origin }
                if candidates.count > 1 || (body && !candidates.isEmpty) { return CitationFinding(link, .ambiguous) }
                guard body || candidates.first?.name.utf8.elementsEqual(origin.utf8) == true else {
                    return CitationFinding(link, .missing)
                }
                return try topic(link, entry: entry, file: candidates.first, title: title,
                                 locator: locator, remaining: &remaining)
            case let .clipping(_, labels):
                let candidates = sources.filter { $0.name == labels.first }
                guard candidates.count <= 1 else { return CitationFinding(link, .ambiguous) }
                if labels.count == Rule.attachmentLabels {
                    guard let file = candidates.first, let name = labels.first, file.name.utf8.elementsEqual(name.utf8)
                    else { return CitationFinding(link, .missing) }
                    return try clip(link, entry: entry, file: file, locator: labels.last, remaining: &remaining)
                }
                // A lone field could be a filename or a heading. Never use a
                // coincidental filename to choose between two possible texts.
                let note = try clip(link, entry: entry, file: nil, locator: labels.first, remaining: &remaining)
                guard let file = candidates.first else { return note }
                let original = try clip(link, entry: entry, file: file, locator: nil, remaining: &remaining)
                if note.state == .limited || original.state == .limited { return CitationFinding(link, .limited) }
                if note.state == .missing { return original }
                if original.state == .missing { return note }
                return CitationFinding(link, .ambiguous)
            }
        }

        private mutating func clip(_ link: CitationLink, entry: Entry, file: Source?, locator: String?,
                                   remaining: inout Int) throws -> CitationFinding {
            let key = file?.id
            if pages[key] == nil {
                guard reserve(entry, file: file, remaining: &remaining) else { return CitationFinding(link, .limited) }
                let page = ReadingPage(entry: entry, sourceID: key)
                guard page.sourceID == key, let content = ClippingAnchor.Content(entry, page) else {
                    return CitationFinding(link, .unavailable)
                }
                pages[key] = content
            }
            let unit = MemoryLayout<UInt16>.stride
            guard let content = pages[key], content.text.length <= remaining / unit else {
                return CitationFinding(link, .limited)
            }
            remaining -= content.text.length * unit
            let match = content.matches(link.citation.quote)
            try Task.checkCancellation()
            switch match {
            case .absent: return CitationFinding(link, .missing)
            case .ambiguous: return CitationFinding(link, .ambiguous)
            case .unique(let range):
                let page = content.page
                let current = page.location(at: range.location) ?? page.outline.last { $0.id <= range.location }?.label
                if let locator, current.flatMap(ClippingAnchor.label) != locator {
                    // A removed attachment without a page label can look like
                    // a body heading. Do not certify a fallback to plain text.
                    if file == nil {
                        if current == nil { return CitationFinding(link, .missing) }
                        return CitationFinding(link, .unavailable)
                    }
                    return CitationFinding(link, .moved)
                }
                return CitationFinding(link, .matched)
            }
        }

        private mutating func topic(_ link: CitationLink, entry: Entry, file: Source?, title: String,
                                    locator: String, remaining: inout Int) throws -> CitationFinding {
            let key = file?.id
            if invalidTopics.contains(key) { return CitationFinding(link, .unavailable) }
            if topics[key] == nil {
                guard reserve(entry, file: file, remaining: &remaining) else { return CitationFinding(link, .limited) }
                do { topics[key] = try Positions(entry: entry, file: file) }
                catch is CancellationError { throw CancellationError() }
                catch { invalidTopics.insert(key); return CitationFinding(link, .unavailable) }
            }
            guard let positions = topics[key] else { return CitationFinding(link, .unavailable) }
            if let exact = positions.byText[Data(link.citation.quote.utf8)] {
                guard case .single(let item) = exact else { return CitationFinding(link, .ambiguous) }
                guard item.complete else { return CitationFinding(link, .incomplete) }
                return CitationFinding(link, item.locator.utf8.elementsEqual(locator.utf8) ? .matched : .moved, item)
            }
            guard let atLocator = positions.byLocation[Data(locator.utf8)] else { return CitationFinding(link, .missing) }
            guard case .single(let item) = atLocator, case .single = positions.byText[Data(item.text.utf8)] else {
                return CitationFinding(link, .ambiguous)
            }
            guard item.complete else { return CitationFinding(link, .incomplete) }
            guard entry.doc.title.utf8.elementsEqual(title.utf8) else { return CitationFinding(link, .unavailable) }
            return CitationFinding(link, .possibleChange, item)
        }

        private mutating func reserve(_ entry: Entry, file: Source?, remaining: inout Int) -> Bool {
            if oversized.contains(file?.id) { return false }
            guard let bytes = CitationReview.cost(entry, file: file), bytes <= remaining else {
                oversized.insert(file?.id)
                return false
            }
            remaining -= bytes
            return true
        }

    }

    static func cost(_ entry: Entry, file: Source?) -> Int? {
        var bytes = 0
        if let file {
            guard file.segments.count <= Rule.maxPositions else { return nil }
            for segment in file.segments {
                guard segment.text.utf8.count <= Rule.maxOriginBytes - bytes else { return nil }
                bytes += segment.text.utf8.count
                guard segment.locator.utf8.count <= Rule.maxOriginBytes - bytes else { return nil }
                bytes += segment.locator.utf8.count
            }
        } else {
            bytes = entry.doc.body.utf8.count
        }
        return bytes <= Rule.maxOriginBytes ? bytes : nil
    }

    private enum Slot {
        case single(Passage), repeated
    }

    /// Preserve blank lines when computing line numbers. Every segment is
    /// considered, including ones beyond the original preview's sampling cap.
    private struct Positions {
        var byText = [Data: Slot]()
        var byLocation = [Data: Slot]()

        init(entry: Entry, file: Source?) throws {
            if let file {
                for (position, segment) in file.segments.enumerated() {
                    try add(segment.text, sourceID: file.id, position: position, locator: segment.locator)
                }
            } else {
                try MarkdownPolicy.validate(entry.doc.body)
                let lines = entry.doc.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                for (position, line) in lines.enumerated() where !line.allSatisfy(\.isWhitespace) {
                    try add(String(line), sourceID: nil, position: position, locator: TopicPolicy.line(position))
                }
            }
        }

        private mutating func add(_ raw: String, sourceID: UUID?, position: Int, locator: String) throws {
            try Task.checkCancellation()
            try PlanPolicy.check(locator, TopicPolicy.locatorField, limit: ClippingPolicy.maxLocator)
            let excerpt = try TopicExcerpt.excerpt(raw)
            let folded = excerpt.contains(where: \.isNewline)
            let text = folded ? ClippingMarkdown.decodedLiteral(ClippingMarkdown.literal(excerpt)) ?? excerpt : excerpt
            let item = Passage(sourceID: sourceID, position: position, locator: locator, text: text,
                               complete: !folded && !Rule.incomplete(text))
            let key = Data(text.utf8), label = Data(locator.utf8)
            byText[key] = byText[key] == nil ? .single(item) : .repeated
            byLocation[label] = byLocation[label] == nil ? .single(item) : .repeated
        }
    }
}

/// An explicit new selection must be reproducible from the visible source.
/// A filename alone cannot identify an attachment that lost its page label.
struct OrdinaryCitationReview {
    private var remaining = Policy.maxIndexedText
    private static let attachmentFieldCount = 2
    private var rendered: (document: CitationDocument, content: ClippingAnchor.Content)?
    static let cannotVerify = Problem("无法唯一核实新原句。请检查完整原文、出处和当前范围。")

    mutating func propose(_ old: CitationFinding, text: String, confirmedBody: Bool = false) throws -> CitationFinding {
        try Task.checkCancellation()
        let link = old.link
        guard old.canSelectPassage, case .available(let document) = link.resolution,
              document.stable, document.id == link.citation.source, document.id != link.note.id,
              case .clipping(let library, let labels) = link.citation.kind,
              library.utf8.elementsEqual(document.entry.libraryName.utf8),
              text.utf8.count <= ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size,
              !text.clean.isEmpty, text == text.clean, text.count <= ClippingPolicy.maxQuote,
              !text.hasSuffix(TopicPolicy.ellipsis), !text.hasSuffix("...") else { throw Self.cannotVerify }
        let entry = document.entry
        let files = entry.doc.sources
        guard files.count <= Policy.maxFiles, Set(files.map(\.id)).count == files.count else { throw Self.cannotVerify }
        let matches = files.filter { $0.name == labels.first }
        let file: Source?
        if labels.count == Self.attachmentFieldCount {
            guard matches.count == 1, let match = matches.first, let name = labels.first,
                  match.name.utf8.elementsEqual(name.utf8) else { throw Self.cannotVerify }
            file = match
        } else {
            // A missing file with no page label looks like a renamed heading.
            // Never silently reinterpret it as text from the parent document.
            guard matches.isEmpty, labels.count < Self.attachmentFieldCount,
                  !old.requiresBodyConfirmation || confirmedBody else { throw Self.cannotVerify }
            file = nil
        }
        let content: ClippingAnchor.Content
        if let rendered, rendered.content.page.sourceID == file?.id, rendered.document.matches(entry) {
            content = rendered.content
        } else {
            guard let bytes = CitationReview.cost(entry, file: file), bytes <= remaining else {
                throw CitationPolicy.oversized
            }
            remaining -= bytes
            let page = ReadingPage(entry: entry, sourceID: file?.id)
            guard page.sourceID == file?.id, let current = ClippingAnchor.Content(entry, page)
            else { throw Self.cannotVerify }
            content = current
            rendered = (document, current)
        }
        let page = content.page
        let unit = MemoryLayout<UInt16>.stride
        guard content.text.length <= remaining / unit else { throw CitationPolicy.oversized }
        remaining -= content.text.length * unit
        guard let span = content.uniqueMatch(text) else { throw Self.cannotVerify }
        let result = try ClippingAnchor.capture(entry: entry, page: page, selection: span)
        guard result.quote.utf8.elementsEqual(text.utf8),
              result.locator != nil || file == nil,
              !text.utf8.elementsEqual(link.citation.quote.utf8) || result.locator != labels.last else {
            throw Self.cannotVerify
        }
        let passage = CitationFinding.Passage(sourceID: file?.id, position: span.location,
                                              locator: result.locator ?? "", text: result.quote, complete: true)
        try Task.checkCancellation()
        return CitationFinding(link, .possibleChange, passage, confirmedBody: old.requiresBodyConfirmation && confirmedBody)
    }

    static func header(_ citation: NoteCitation, _ passage: CitationFinding.Passage) throws -> String {
        guard case .clipping(let library, var labels) = citation.kind else { throw cannotVerify }
        if passage.sourceID == nil {
            labels = passage.locator.isEmpty ? [] : [passage.locator]
        } else {
            guard labels.count == attachmentFieldCount, !passage.locator.isEmpty else { throw cannotVerify }
            labels[labels.count - 1] = passage.locator
        }
        let link = ClippingMarkdown.Format.documentLink + "(" + citation.source.link + ")"
        return (([library] + labels).map(ClippingMarkdown.field) + [link])
            .joined(separator: ClippingMarkdown.Format.separator)
    }
}

extension CitationFinding {
    var requiresBodyConfirmation: Bool {
        guard case .clipping(_, let labels) = link.citation.kind else { return false }
        return labels.count == 1
    }

    var canSelectPassage: Bool {
        guard case .clipping(_, let labels) = link.citation.kind, case .available(let source) = link.resolution,
              link.canEditNote else { return false }
        if requiresBodyConfirmation, source.entry.doc.sources.contains(where: { $0.name == labels.first }) {
            return false
        }
        switch state {
        case .missing, .moved, .possibleChange, .unavailable: return true
        default: return false
        }
    }
}
