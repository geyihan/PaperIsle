import Foundation
import IsleCore

/// Local, opt-in search. A text query is a literal sentence, not a second
/// copy of the catalogue filter language. The caller validates seed scope.
struct SemanticIntent: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case sentence(String)
        case similar(EntryKey)
    }

    let source: Source

    init(query: String) throws {
        guard query.utf8.count <= ReadingPolicy.maxQueryBytes, query.count <= Policy.maxQuery,
              query.rangeOfCharacter(from: SemanticPolicy.forbidden) == nil,
              !query.clean.isEmpty else { throw SemanticPolicy.invalidQuery }
        source = .sentence(query.clean)
    }

    init(similarTo key: EntryKey) { source = .similar(key) }
}

enum SemanticPolicy {
    static let maxCandidates = 256
    static let maxPassages = 3
    static let maxPassageCharacters = 240
    static let maxPassageBytes = maxPassageCharacters * MemoryLayout<Unicode.Scalar>.size
    static let maxResults = 12
    static let maxDimensions = 4096
    static let cosineRange = -1.0...1.0
    static let forbidden = CharacterSet.controlCharacters.union(.newlines)
    static let invalidQuery = Problem("请输入单行搜索内容，最多 \(Policy.maxQuery) 个字符。")
    static let invalidVector = Problem("本机语义模型返回的数据无效。")
    static let incompatible = Problem("无法比较不同语言或版本的向量。")
    static let invalidRank = Problem("检索结果的分值或位置无效。")
}

struct SemanticVector: Sendable {
    enum Language: Sendable { case simplifiedChinese, traditionalChinese, english }

    private let language: Language
    private let revision: Int
    private let unit: [Double]

    init(_ values: [Double], language: Language, revision: Int) throws {
        guard revision > .zero, !values.isEmpty, values.count <= SemanticPolicy.maxDimensions,
              values.allSatisfy(\.isFinite), let scale = values.lazy.map(\.magnitude).max(), scale > .zero
        else { throw SemanticPolicy.invalidVector }
        // Dividing by the largest magnitude first keeps the squared sum
        // finite even for subnormal inputs and values near Double.max.
        let scaled = values.map { $0 / scale }
        let length = scaled.reduce(Double.zero) { $0 + $1 * $1 }.squareRoot()
        unit = scaled.map { $0 / length }
        self.language = language
        self.revision = revision
    }

    func cosine(with other: Self) throws -> Double {
        guard language == other.language, revision == other.revision, unit.count == other.unit.count
        else { throw SemanticPolicy.incompatible }
        let product = zip(unit, other.unit).reduce(Double.zero) { $0 + $1.0 * $1.1 }
        guard product.isFinite else { throw SemanticPolicy.invalidVector }
        let bounds = SemanticPolicy.cosineRange
        return min(bounds.upperBound, max(bounds.lowerBound, product))
    }
}

struct SemanticRank: Equatable, Sendable {
    let score: Double
    let position: Int

    init(score: Double, position: Int) throws {
        guard score.isFinite, SemanticPolicy.cosineRange.contains(score),
              (0..<SemanticPolicy.maxCandidates).contains(position) else { throw SemanticPolicy.invalidRank }
        self.score = score
        self.position = position
    }

    /// Higher similarity wins. Preserve the user's catalogue order on ties.
    func precedes(_ other: Self) -> Bool {
        score == other.score ? position < other.position : score > other.score
    }
}
