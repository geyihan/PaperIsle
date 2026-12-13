import Foundation

/// One page with visible text. Page numbers refer to the original attachment,
/// including pages skipped because an embedded text layer was already present.
package struct OCRPage: Codable, Hashable, Sendable {
    package let number: Int
    package let text: String

    package init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

/// The enclosing cache stores the engine version. Do not persist translated
/// UI labels as the format discriminator or trust an unchecked decoded value.
package struct OCRRecord: Codable, Equatable, Sendable {
    package static let version = 1
    package let digest: String
    package let kind: AttachmentFormat.Kind
    package let pageCount: Int
    package let pages: [OCRPage]

    private enum CodingKeys: CodingKey { case digest, kind, pageCount, pages }
    private enum Media: String, Codable { case image, pdf }
    static let invalid = Problem("本机文字识别记录无效，请重新识别。")
    static let tooLarge = Problem("识别结果超过单份文字上限，请拆分原件后重试。")

    package init(digest: String, kind: AttachmentFormat.Kind, pageCount: Int, pages: [OCRPage]) throws {
        self.digest = digest
        self.kind = kind
        self.pageCount = pageCount
        self.pages = pages
        try validate()
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let digest = try values.decode(String.self, forKey: .digest)
        let media = try values.decode(Media.self, forKey: .kind)
        let count = try values.decode(Int.self, forKey: .pageCount)
        guard LibraryFormat.validDigest(digest), (1...Policy.maxPages).contains(count) else { throw Self.invalid }
        var list = try values.nestedUnkeyedContainer(forKey: .pages)
        var pages = [OCRPage]()
        while !list.isAtEnd {
            guard pages.count < count else { throw Self.invalid }
            pages.append(try list.decode(OCRPage.self))
        }
        try self.init(digest: digest, kind: media == .image ? .image : .pdf, pageCount: count, pages: pages)
    }

    package func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(digest, forKey: .digest)
        try values.encode(kind == .image ? Media.image : .pdf, forKey: .kind)
        try values.encode(pageCount, forKey: .pageCount)
        try values.encode(pages, forKey: .pages)
    }

    package func validate() throws {
        guard LibraryFormat.validDigest(digest), kind == .pdf || kind == .image,
              (1...Policy.maxPages).contains(pageCount), pages.count <= pageCount else { throw Self.invalid }
        var budget = TextBudget()
        var previous = 0
        for page in pages {
            guard page.number > previous, page.number <= pageCount else { throw Self.invalid }
            try budget.add(page.text)
            previous = page.number
        }
    }

    /// Also checked while recognition is running, so large PDFs never accumulate
    /// several hundred pages of over-budget intermediate text.
    struct TextBudget {
        private var bytes = Policy.maxRecord
        private var characters = Policy.maxText

        mutating func add(_ text: String) throws {
            try consume(text)
            guard !text.isEmpty, text == text.clean,
                  text.rangeOfCharacter(from: LibraryFormat.badText) == nil else { throw OCRRecord.invalid }
        }

        mutating func consume(_ text: String) throws {
            guard text.utf8.count <= bytes, text.count <= characters else { throw OCRRecord.tooLarge }
            bytes -= text.utf8.count
            characters -= text.count
        }
    }
}
