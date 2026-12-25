import Foundation
import Testing
@testable import IsleStorage

@Suite("MarkdownHeader")
struct MarkdownHeaderTests {
    private enum Fixtures {
        static let primaryID = UUID(uuid: (
            0x55, 0x0E, 0x84, 0x00, 0xE2, 0x9B, 0x41, 0xD4,
            0xA7, 0x16, 0x44, 0x66, 0x55, 0x44, 0x00, 0x00
        ))
        static let secondaryID = UUID(uuid: (
            0x6B, 0xA7, 0xB8, 0x10, 0x9D, 0xAD, 0x11, 0xD1,
            0x80, 0xB4, 0x00, 0xC0, 0x4F, 0xD4, 0x30, 0xC8
        ))

        static let plainMarkdown = """
            # Plain Note

            Intro paragraph.

            ---

            After horizontal rule.
            """

        static let withUnrelatedID = """
            ---
            paperisle-id: \(primaryID.uuidString)
            id: external-42
            title: "Note"
            ---
            Body text.
            """

        static let crlfWithCommentsAndNestedYAML = [
            "---",
            "# header comment",
            "paperisle-id: \(primaryID.uuidString)",
            "meta:",
            "  author: Ada",
            "  nested:",
            "    flag: true",
            "---",
            "Line one",
            "Line two"
        ].joined(separator: "\r\n") + "\r\n"

        static let inlineArrayTags = """
            ---
            paperisle-id: \(primaryID.uuidString)
            title: Inline Tags
            tags: [alpha, beta]
            ---
            Inline body.
            """

        static let blockListTags = """
            ---
            paperisle-id: \(primaryID.uuidString)
            title: Block Tags
            tags:
              - gamma
              - delta
            author: Sam
            ---
            Block body.
            """

        static let duplicateID = """
            ---
            paperisle-id: \(primaryID.uuidString)
            paperisle-id: \(secondaryID.uuidString)
            ---
            Duplicate ID body.
            """

        static let invalidID = """
            ---
            paperisle-id: not-a-canonical-uuid
            ---
            Invalid ID body.
            """

        static let unclosedHeader = """
            ---
            paperisle-id: \(primaryID.uuidString)
            title: Missing Closing Fence
            """
    }

    @Test("Plain markdown without header preserves body including horizontal rule and round-trips")
    func plainMarkdownRoundTrip() throws {
        let header = try MarkdownHeader(Fixtures.plainMarkdown)
        #expect(header.id == nil)
        #expect(header.tags.isEmpty)
        #expect(header.body == Fixtures.plainMarkdown)

        let rendered = try header.render(
            id: Fixtures.primaryID,
            tags: ["swift", "notes"],
            body: header.body
        )
        let reopened = try MarkdownHeader(rendered)
        #expect(reopened.id == Fixtures.primaryID)
        #expect(reopened.tags == ["swift", "notes"])
        #expect(reopened.body == Fixtures.plainMarkdown)
    }

    @Test("Front matter parses canonical paperisle-id and preserves unrelated id field")
    func canonicalIDAndUnrelatedIDPreserved() throws {
        let header = try MarkdownHeader(Fixtures.withUnrelatedID)
        #expect(header.id == Fixtures.primaryID)
        #expect(header.body == "Body text.")

        let rendered = try header.render(
            id: Fixtures.secondaryID,
            tags: ["archive"],
            body: header.body
        )
        #expect(rendered.contains("id: external-42"))
        #expect(rendered.contains("title: \"Note\""))

        let reopened = try MarkdownHeader(rendered)
        #expect(reopened.id == Fixtures.secondaryID)
        #expect(reopened.tags == ["archive"])
        #expect(reopened.body == header.body)
    }

    @Test("CRLF line endings, comments, and nested unknown YAML are preserved")
    func preservesCRLFCommentsAndNestedYAML() throws {
        let header = try MarkdownHeader(Fixtures.crlfWithCommentsAndNestedYAML)
        #expect(header.id == Fixtures.primaryID)

        let rendered = try header.render(
            id: Fixtures.primaryID,
            tags: ["updated"],
            body: header.body
        )
        #expect(rendered.contains("\r\n"))
        #expect(rendered.contains("# header comment"))
        #expect(rendered.contains("meta:\r\n  author: Ada\r\n  nested:\r\n    flag: true"))

        let reopened = try MarkdownHeader(rendered)
        #expect(reopened.id == Fixtures.primaryID)
        #expect(reopened.tags == ["updated"])
        #expect(reopened.body == header.body)
    }

    @Test("Parses inline array and block list tags and replaces tags while keeping other fields")
    func parsesAndReplacesTagsPreservingOtherFields() throws {
        let inlineHeader = try MarkdownHeader(Fixtures.inlineArrayTags)
        #expect(inlineHeader.tags == ["alpha", "beta"])

        let blockHeader = try MarkdownHeader(Fixtures.blockListTags)
        #expect(blockHeader.tags == ["gamma", "delta"])

        let rendered = try blockHeader.render(
            id: Fixtures.primaryID,
            tags: ["replaced"],
            body: blockHeader.body
        )
        #expect(rendered.contains("title: Block Tags"))
        #expect(rendered.contains("author: Sam"))

        let reopened = try MarkdownHeader(rendered)
        #expect(reopened.id == Fixtures.primaryID)
        #expect(reopened.tags == ["replaced"])
        #expect(reopened.body == blockHeader.body)
    }

    @Test("Duplicate paperisle-id throws")
    func duplicatePaperisleIDThrows() {
        #expect(throws: (any Error).self) {
            _ = try MarkdownHeader(Fixtures.duplicateID)
        }
    }

    @Test("Invalid paperisle-id and unclosed header throw")
    func invalidIDAndUnclosedHeaderThrow() {
        #expect(throws: (any Error).self) {
            _ = try MarkdownHeader(Fixtures.invalidID)
        }
        #expect(throws: (any Error).self) {
            _ = try MarkdownHeader(Fixtures.unclosedHeader)
        }
    }
}
