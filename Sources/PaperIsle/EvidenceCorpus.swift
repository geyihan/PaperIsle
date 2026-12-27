import Foundation
import IsleCore

/// A bounded, transient collection of displayed passages. Do not use
/// SemanticCorpus's title and leading snippets as evidence about a whole note.
struct EvidenceCorpus: Sendable {
    struct Coverage: Equatable, Sendable {
        let eligible: Int
        var inspected = 0
        var unavailable = 0
        var truncated = false
        var omitted: Int { eligible - inspected }
        var partial: Bool { truncated || omitted > 0 || unavailable > 0 }
    }

    let passages: [EvidencePassage]
    let coverage: Coverage

    init(selection: SemanticSelection, checked: Set<EntryKey>? = nil) throws {
        try Task.checkCancellation()
        let eligible = try Self.documents(selection, checked: checked)
        var collector = Collector(coverage: Coverage(eligible: eligible.count))
        for entry in eligible.prefix(QuestionPolicy.maxDocuments) {
            try Task.checkCancellation()
            guard !collector.full else { break }
            try autoreleasepool { try collector.collect(entry) }
        }
        try Task.checkCancellation()
        passages = collector.passages
        coverage = collector.coverage
    }

    /// nil means the current view. An explicitly empty or stale subset must
    /// not fall back to the entire view, even if one requested ID still exists.
    static func documents(_ selection: SemanticSelection, checked: Set<EntryKey>?) throws -> [Entry] {
        try Task.checkCancellation()
        if let checked {
            guard !checked.isEmpty else { throw QuestionPolicy.invalidScope }
            guard checked.count <= QuestionPolicy.maxDocuments else { throw QuestionPolicy.tooMany }
        }
        guard selection.shelves.count <= CitationPolicy.maxShelves else { throw QuestionPolicy.invalidScope }
        for shelf in selection.shelves {
            try Task.checkCancellation()
            let docs = shelf.library.documents
            guard shelf.library.root.isFileURL, docs.count <= Policy.maxTopics,
                  Set(docs.map(\.id)).count == docs.count else { throw QuestionPolicy.invalidScope }
        }
        let entries = try selection.entries()
        guard let checked else { return entries }
        let selected = entries.filter { checked.contains($0.id) }
        guard selected.count == checked.count else { throw QuestionPolicy.invalidScope }
        return selected
    }

    /// Rebuild only the requested document, using the same bounded reader
    /// and style rules as initial collection, even for a changed snapshot.
    static func confirms(_ quote: EvidencePassage, in entry: Entry) throws -> Bool {
        try Task.checkCancellation()
        guard let current = try? EvidenceOrigin(entry: entry, sourceID: quote.origin.sourceID),
              current == quote.origin else { return false }
        var collector = Collector(coverage: Coverage(eligible: 1))
        try collector.collect(entry)
        try Task.checkCancellation()
        return collector.passages.contains { item in
            item == quote && item.text.utf8.elementsEqual(quote.text.utf8)
        }
    }

    private struct Collector {
        var coverage: Coverage
        var passages = [EvidencePassage]()
        var inputLeft = QuestionPolicy.maxInputBytes
        var outputLeft = QuestionPolicy.maxEvidenceBytes
        var inDocument = 0
        var full: Bool {
            passages.count >= QuestionPolicy.maxPassages || inputLeft == 0 || outputLeft == 0
        }

        mutating func collect(_ entry: Entry) throws {
            coverage.inspected += 1
            inDocument = 0
            let doc = entry.doc
            guard CitationDocument(entry: entry).stable,
                  doc.sources.count <= Policy.maxFiles, Set(doc.sources.map(\.id)).count == doc.sources.count,
                  (try? MarkdownPolicy.validate(doc.body)) != nil else {
                coverage.unavailable += 1
                return
            }
            if !doc.body.clean.isEmpty {
                try page(entry, file: nil, bytes: doc.body.utf8.count)
            }
            for file in doc.sources {
                try Task.checkCancellation()
                guard !full, inDocument < QuestionPolicy.maxPassagesPerDocument else {
                    coverage.truncated = true
                    break
                }
                guard !file.segments.isEmpty, file.segments.count <= Policy.maxSegments else {
                    coverage.unavailable += 1
                    continue
                }
                guard let bytes = try Self.segmentBytes(file) else {
                    coverage.truncated = true
                    continue
                }
                try page(entry, file: file, bytes: bytes)
            }
        }

        private static func segmentBytes(_ file: Source) throws -> Int? {
            var bytes = 0
            for part in file.segments {
                try Task.checkCancellation()
                guard part.text.utf8.count <= QuestionPolicy.maxPageBytes - bytes else { return nil }
                bytes += part.text.utf8.count
                guard part.locator.utf8.count <= QuestionPolicy.maxPageBytes - bytes else { return nil }
                bytes += part.locator.utf8.count
            }
            return bytes
        }

        private mutating func page(_ entry: Entry, file: Source?, bytes: Int) throws {
            try Task.checkCancellation()
            guard bytes <= QuestionPolicy.maxPageBytes, bytes <= inputLeft else {
                coverage.truncated = true
                return
            }
            inputLeft -= bytes
            guard let origin = try? EvidenceOrigin(entry: entry, sourceID: file?.id) else {
                coverage.unavailable += 1
                return
            }
            let page = ReadingPage(entry: entry, sourceID: file?.id)
            try Task.checkCancellation()
            guard page.sourceID == origin.sourceID, let content = ClippingAnchor.Content(entry, page) else {
                coverage.unavailable += 1
                return
            }
            var heading: String?
            for run in page.runs {
                try Task.checkCancellation()
                switch run.style {
                case .heading:
                    if file == nil { heading = ClippingAnchor.label(content.text.substring(with: run.range)) }
                    continue
                case .body, .code, .quote: break
                default: continue
                }
                guard inDocument < QuestionPolicy.maxPassagesPerDocument, outputLeft > 0,
                      passages.count < QuestionPolicy.maxPassages else { coverage.truncated = true; break }
                guard content.permits(run.range), content.indices(run.range) != nil else {
                    coverage.unavailable += 1
                    continue
                }
                let locator: String?
                if let file {
                    guard let index = run.segmentIndex, file.segments.indices.contains(index) else {
                        coverage.unavailable += 1
                        continue
                    }
                    locator = ClippingAnchor.label(file.segments[index].locator)
                } else { locator = heading }
                try split(content.text.substring(with: run.range), offset: run.range.location, origin: origin,
                          segment: run.segmentIndex, locator: locator)
            }
        }

        /// Trim at character boundaries only. An overlong sentence is omitted
        /// rather than cutting off a qualification or joining unrelated text.
        private mutating func split(_ string: String, offset: Int, origin: EvidenceOrigin,
                                    segment: Int?, locator: String?) throws {
            var start = string.startIndex
            var cursor = start
            var position = offset
            while cursor < string.endIndex {
                if Task.isCancelled { throw CancellationError() }
                let character = string[cursor]
                string.formIndex(after: &cursor)
                guard cursor == string.endIndex || character.isNewline ||
                      Boundary.end.contains(character) ||
                      (character == Boundary.period && string[cursor].isWhitespace) else { continue }
                while cursor < string.endIndex && Boundary.closing.contains(string[cursor]) {
                    string.formIndex(after: &cursor)
                }
                let chunk = string[start..<cursor]
                let location = position
                position += chunk.utf16.count
                start = cursor
                let trimmed = chunk.drop(while: \.isWhitespace)
                guard let last = trimmed.lastIndex(where: { !$0.isWhitespace }) else { continue }
                let sentence = trimmed[...last]
                guard inDocument < QuestionPolicy.maxPassagesPerDocument,
                      passages.count < QuestionPolicy.maxPassages else { coverage.truncated = true; return }
                guard sentence.utf8.count <= min(outputLeft, QuestionPolicy.maxTextBytes),
                      sentence.count <= QuestionPolicy.maxText else { coverage.truncated = true; continue }
                let range = NSRange(location: location + chunk[..<trimmed.startIndex].utf16.count,
                                    length: sentence.utf16.count)
                guard let value = try? EvidencePassage(origin: origin, segment: segment, locator: locator,
                                                        range: range, text: String(sentence)) else {
                    coverage.unavailable += 1
                    continue
                }
                outputLeft -= sentence.utf8.count
                inDocument += 1
                passages.append(value)
            }
        }
    }

    private enum Boundary {
        static let end: Set<Character> = ["。", "！", "？", "!", "?"]
        static let period: Character = "."
        static let closing: Set<Character> = ["”", "’", "」", "』", "）", ")", "\""]
    }
}
