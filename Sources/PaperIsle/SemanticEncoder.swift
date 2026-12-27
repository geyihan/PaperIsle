import Foundation
import NaturalLanguage
import IsleCore

/// The encoder belongs to one search job. Neither the system objects nor
/// document vectors are shared with another task or persisted.
final class SemanticEncoder {
    typealias Language = SemanticVector.Language
    typealias Detector = (String) -> Language?
    typealias Loader = (Language) -> Model?

    struct Model {
        let revision: Int
        let dimension: Int
        let vector: (String) -> [Double]?
    }

    enum Fallback: Equatable, Sendable {
        case unsuitableText, unavailable, invalidOutput
    }

    struct Representation: Sendable {
        enum Feature: Sendable {
            case vector(SemanticVector)
            case text(Fallback)
        }

        let text: String
        let feature: Feature

        var fallback: Fallback? {
            guard case .text(let cause) = feature else { return nil }
            return cause
        }

        /// Missing or incompatible resources never count as semantic matches.
        func similarity(to other: Self) -> Double? {
            guard case .vector(let a) = feature, case .vector(let b) = other.feature else { return nil }
            return try? a.cosine(with: b)
        }

        func contains(_ query: Self) -> Bool {
            text.range(of: query.text, options: SemanticPolicy.literalOptions) != nil
        }
    }

    private let detect: Detector
    private let load: Loader
    private var models = [Language: Model]()
    private var missing = Set<Language>()

    init(detect: @escaping Detector, load: @escaping Loader) {
        self.detect = detect
        self.load = load
    }

    convenience init() {
        self.init(detect: Self.systemLanguage, load: Self.systemModel)
    }

    func encode(_ text: String) throws -> Representation {
        try Task.checkCancellation()
        guard text.utf8.count <= SemanticPolicy.maxPassageBytes,
              text.count <= SemanticPolicy.maxPassageCharacters, !text.clean.isEmpty else {
            throw SemanticPolicy.invalidPassage
        }
        func plain(_ reason: Fallback) -> Representation {
            Representation(text: text, feature: .text(reason))
        }
        let sentence = text.split(whereSeparator: \.isWhitespace).joined(separator: SemanticPolicy.space)
        guard sentence.rangeOfCharacter(from: SemanticPolicy.forbidden) == nil,
              let script = SemanticPolicy.script(of: sentence),
              let language = detect(sentence), script.accepts(language) else { return plain(.unsuitableText) }
        try Task.checkCancellation()
        guard !missing.contains(language) else { return plain(.unavailable) }
        if models[language] == nil {
            guard let model = load(language) else {
                missing.insert(language)
                return plain(.unavailable)
            }
            models[language] = model
        }
        try Task.checkCancellation()
        guard let model = models[language], model.dimension > .zero,
              model.dimension <= SemanticPolicy.maxDimensions, model.revision > .zero,
              let values = model.vector(sentence), values.count == model.dimension,
              let vector = try? SemanticVector(values, language: language, revision: model.revision) else {
            return plain(.invalidOutput)
        }
        try Task.checkCancellation()
        return Representation(text: text, feature: .vector(vector))
    }

    private static func systemLanguage(_ text: String) -> Language? {
        switch NLLanguageRecognizer.dominantLanguage(for: text) {
        case .simplifiedChinese: .simplifiedChinese
        case .traditionalChinese: .traditionalChinese
        case .english: .english
        default: nil
        }
    }

    private static func systemModel(_ language: Language) -> Model? {
        let locale: NLLanguage = switch language {
        case .simplifiedChinese: .simplifiedChinese
        case .traditionalChinese: .traditionalChinese
        case .english: .english
        }
        guard !NLEmbedding.supportedSentenceEmbeddingRevisions(for: locale).isEmpty,
              let embedding = NLEmbedding.sentenceEmbedding(for: locale),
              embedding.language == locale,
              let revision = Int(exactly: embedding.revision), let dimension = Int(exactly: embedding.dimension)
        else { return nil }
        return Model(revision: revision, dimension: dimension) { embedding.vector(for: $0) }
    }
}

extension SemanticPolicy {
    static let invalidPassage = Problem("待检索片段为空或超过长度限制。")
    static let literalOptions: String.CompareOptions = [.caseInsensitive, .widthInsensitive]
    static let space = " "
    private static let minimumLetters = 2
    private static let han = #"^\p{Han}+$"#
    private static let latin = #"^\p{Latin}+$"#

    enum Script {
        case han, latin

        func accepts(_ language: SemanticVector.Language) -> Bool {
            switch language {
            case .simplifiedChinese, .traditionalChinese: self == .han
            case .english: self == .latin
            }
        }
    }

    static func script(of text: String) -> Script? {
        let letters = String(text.unicodeScalars.filter { CharacterSet.letters.contains($0) })
        guard letters.count >= minimumLetters else { return nil }
        if letters.range(of: han, options: .regularExpression) != nil { return .han }
        if letters.range(of: latin, options: .regularExpression) != nil { return .latin }
        return nil
    }
}
