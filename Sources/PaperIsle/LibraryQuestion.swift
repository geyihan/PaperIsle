import Foundation
import IsleCore

enum QuestionPolicy {
    static let maxDocuments = SemanticPolicy.maxCandidates
    static let maxPassages = 4_096
    static let maxPassagesPerDocument = 96
    static let maxPageBytes = Policy.maxRecord
    static let maxInputBytes = Policy.maxBatchBytes
    static let maxEvidenceBytes = 4 * Policy.mebibyte
    static let maxText = SemanticPolicy.maxPassageCharacters
    static let maxTextBytes = SemanticPolicy.maxPassageBytes
    static let maxTerms = Policy.maxQuery
    static let maxResults = 6
    static let maxPerDocument = 2
    static let invalid = Problem("请输入含有具体内容的单行问题，最多 \(Policy.maxQuery) 个字符。")
    static let invalidSource = Problem("原文或位置无效，请刷新知识库后重新提问。")
    static let invalidScope = Problem("目录或勾选范围已变化，请重新选择。")
    static let tooMany = Problem("请将勾选范围缩小到 \(maxDocuments) 篇以内。")
    static let stale = Problem("资料或核对范围已变化，请重新提问。")
}

/// Normalize only the matching copy. Never apply this transformation to a
/// displayed quotation or to its UTF-16 coordinates in the reading view.
struct QuestionTerms: Equatable, Sendable {
    private enum Rule {
        static let locale = Locale(identifier: "en_US_POSIX")
        static let ignored: Set<String> = [
            "a", "an", "the", "and", "or", "of", "to", "for", "by", "at", "on", "in", "from", "with",
            "is", "are", "was", "were", "be", "been", "do", "does", "did", "can", "could", "would",
            "should", "will", "what", "which", "where", "when", "how", "who", "why", "whose", "many",
            "much", "please", "it", "this", "that", "i", "we", "you", "tell", "me", "about"
        ]
        // Longest matching question marker first. Splitting in place avoids
        // inventing pairs between the two sides of a removed phrase.
        static let markers: [Character: [String]] = {
            let phrases = ["为什么", "为什么要", "是什么", "是多少", "什么时候", "什么时间", "什么",
                           "有哪些", "哪一些", "哪些", "有多少", "怎样", "如何", "怎么", "多少",
                           "哪里", "在哪", "何时", "哪天", "哪个", "是否", "能否", "可否", "哪儿",
                           "请问一下", "请问", "请告诉我", "几点", "几时", "是谁", "谁是", "吗", "呢", possessive]
            return Dictionary(grouping: phrases.sorted { $0.count > $1.count }, by: { $0.first })
                .reduce(into: [:]) { if let key = $1.key { $0[key] = $1.value } }
        }()
        static let possessive = "的"
        static let apostrophes: Set<Character> = ["'", "’"]
        static let apostrophe: Character = "'"
        static let width = 2
        static let numericSeparators: Set<Character> = [".", ":", "/", "-"]
        static let signs: Set<Character> = ["-", "+", "−"]
        static let percent: Character = "%"
        static let connector: Character = "_"
    }

    let terms: Set<String>
    let numbers: Set<String>
    let phrases: [String]

    init(_ value: String) {
        let normalized = value.folding(options: [.widthInsensitive], locale: Rule.locale).lowercased()
        var rest = normalized[...]
        var words = Set<String>(), numbers = Set<String>(), phrases = [String]()
        var ideographs = "", word = ""
        func finishWord() {
            defer { word.removeAll(keepingCapacity: true) }
            guard !word.isEmpty, !Rule.ignored.contains(word) else { return }
            let numeric = word.contains(where: \.isNumber)
            guard numeric || word.count >= Rule.width else { return }
            if numeric { numbers.insert(word) }
            words.insert(word)
            phrases.append(word)
        }
        func finishPhrase() {
            defer { ideographs.removeAll(keepingCapacity: true) }
            guard ideographs.count >= Rule.width else { return }
            phrases.append(ideographs)
            for (left, right) in zip(ideographs, ideographs.dropFirst()) {
                words.insert(String([left, right]))
            }
        }
        while let character = rest.first {
            if character.unicodeScalars.first?.properties.isIdeographic == true {
                if !word.isEmpty { finishWord() }
                // A single preceding character may be part of a word
                // such as 目的地. Splitting there would discard both halves.
                if let marker = Rule.markers[character]?.first(where: { rest.hasPrefix($0) }),
                   marker != Rule.possessive || ideographs.isEmpty || !ideographs.dropFirst().isEmpty {
                    finishPhrase()
                    rest = rest.dropFirst(marker.count)
                    continue
                }
                ideographs.append(character)
            } else {
                if !ideographs.isEmpty { finishPhrase() }
                if character.isLetter || character.isNumber {
                    word.append(character)
                } else if word.last?.isNumber == true && character == Rule.percent {
                    word.append(character)
                    finishWord()
                } else if word.last?.isNumber == true && Rule.numericSeparators.contains(character)
                            && rest.dropFirst().first?.isNumber == true {
                    word.append(character)
                } else if word.isEmpty && Rule.signs.contains(character) && rest.dropFirst().first?.isNumber == true {
                    word.append(character)
                } else if Rule.apostrophes.contains(character) && word.last?.isLetter == true
                            && rest.dropFirst().first?.isLetter == true {
                    word.append(Rule.apostrophe)
                } else if character == Rule.connector && !word.isEmpty
                            && rest.dropFirst().first.map({ $0.isLetter || $0.isNumber }) == true {
                    word.append(character)
                } else if !word.isEmpty {
                    finishWord()
                }
            }
            rest = rest.dropFirst()
        }
        finishPhrase()
        finishWord()
        terms = words
        self.numbers = numbers
        self.phrases = phrases
    }
}

struct LibraryQuestion: Equatable, Sendable {
    let text: String
    let tokens: QuestionTerms

    /// Editing may temporarily leave the question empty or incomplete.
    static func acceptsInput(_ raw: String) -> Bool {
        raw.utf8.count <= ReadingPolicy.maxQueryBytes && raw.count <= Policy.maxQuery &&
            raw.rangeOfCharacter(from: SemanticPolicy.forbidden) == nil
    }

    init(_ raw: String) throws {
        guard Self.acceptsInput(raw) else { throw QuestionPolicy.invalid }
        let text = raw.clean
        guard !text.isEmpty else { throw QuestionPolicy.invalid }
        let tokens = QuestionTerms(text)
        guard !tokens.terms.isEmpty, tokens.terms.count <= QuestionPolicy.maxTerms else { throw QuestionPolicy.invalid }
        self.text = text
        self.tokens = tokens
    }
}

/// The document key is stable across renames. The remaining fields bind the
/// evidence to a specific readable snapshot without holding an entire library.
struct EvidenceOrigin: Equatable, Sendable {
    let key: EntryKey
    let root: URL
    let revision: UUID
    let modified: Date
    let mode: AccessMode
    let libraryName: String
    let title: String
    let sourceID: UUID?
    let sourceName: String?
    let sourceDigest: String?
    let segmentCount: Int

    init(entry: Entry, sourceID: UUID?) throws {
        guard CitationDocument(entry: entry).stable, entry.library.root.isFileURL,
              entry.doc.modified.timeIntervalSinceReferenceDate.isFinite,
              entry.doc.sources.count <= Policy.maxFiles,
              Set(entry.doc.sources.map(\.id)).count == entry.doc.sources.count else { throw QuestionPolicy.invalidSource }
        try LibraryFormat.validateName(entry.doc.title)
        let name = entry.libraryName
        try PlanPolicy.check(name, TopicPolicy.sourceField, limit: ClippingPolicy.maxLibraryName)
        if let sourceID {
            guard let file = entry.doc.sources.first(where: { $0.id == sourceID }),
                  !file.segments.isEmpty, file.segments.count <= Policy.maxSegments,
                  (try? LibraryFormat.validateOriginal(name: file.name, digest: file.digest)) != nil,
                  file.name.rangeOfCharacter(from: TopicPolicy.pathCharacters) == nil,
                  file.attachmentKind != .image else {
                throw QuestionPolicy.invalidSource
            }
            try PlanPolicy.check(file.name, TopicPolicy.sourceField, limit: Policy.maxFileName)
            sourceName = file.name
            sourceDigest = file.digest
            segmentCount = file.segments.count
        } else {
            sourceName = nil
            sourceDigest = nil
            segmentCount = 0
        }
        self.sourceID = sourceID
        key = entry.id
        root = entry.library.root
        revision = entry.library.revision
        modified = entry.doc.modified
        mode = entry.mode
        libraryName = name
        title = entry.doc.title
    }
}

struct EvidencePassage: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let key: EntryKey
        let revision: UUID
        let sourceID: UUID?
        let range: NSRange
    }

    let origin: EvidenceOrigin
    let segment: Int?
    let locator: String?
    let range: NSRange
    let text: String
    var id: ID { ID(key: origin.key, revision: origin.revision, sourceID: origin.sourceID, range: range) }

    init(origin: EvidenceOrigin, segment: Int?, locator: String?, range: NSRange, text: String) throws {
        guard (origin.sourceID == nil) == (segment == nil),
              segment.map({ (0..<origin.segmentCount).contains($0) }) ?? true,
              range.location >= 0, range.location <= ReadingPolicy.maxPosition,
              range.length > 0, range.length <= ReadingPolicy.maxPosition - range.location,
              text.utf8.count <= QuestionPolicy.maxTextBytes, text.count <= QuestionPolicy.maxText,
              range.length == text.utf16.count, !text.clean.isEmpty,
              text.rangeOfCharacter(from: MarkdownPolicy.invalid) == nil else { throw QuestionPolicy.invalidSource }
        if let locator { try PlanPolicy.check(locator, TopicPolicy.locatorField, limit: ClippingPolicy.maxLocator) }
        self.origin = origin
        self.segment = segment
        self.locator = locator
        self.range = range
        self.text = text
    }
}
