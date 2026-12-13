import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
struct ReadingPaletteTests {
    private func sample() -> ReadingPage {
        let target = Document(title: "发布记录", body: "内容")
        let doc = Document(title: "排查手记", body: "𠀀 参见 [[发布记录]]。\n\n## 文件路径\n\n保留 **发布记录**。",
                           references: [target.title: target.id])
        let library = Library(id: UUID(), name: "交付手册", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc, target])
        return ReadingPage(entry: Entry(library: library, mode: .readOnly, doc: doc), sourceID: nil)
    }

    @Test func focusChangesSpacingAndAlignmentWithoutChangingTextOrLinks() throws {
        let page = sample()
        let link = try #require(page.documentLinks.first)
        for serif in [false, true] {
            let focus = ReadingFormat(size: .regular, serif: serif, focus: true, dark: false)
            let columns = ReadingFormat(size: .regular, serif: serif, focus: false, dark: false)
            let full = focus.render(page), compact = columns.render(page)
            for result in [full, compact] {
                #expect(result.string == page.text)
                #expect(result.attribute(.link, at: link.range.location, effectiveRange: nil) != nil)
            }
            func paragraph(_ style: ReadingPage.Style, in result: NSAttributedString) throws -> NSParagraphStyle {
                let run = try #require(page.runs.first { $0.style == style })
                let attribute = result.attribute(.paragraphStyle, at: run.range.location, effectiveRange: nil)
                return try #require(attribute as? NSParagraphStyle)
            }
            for style in [ReadingPage.Style.info, .title] {
                #expect(try paragraph(style, in: full).alignment == .center)
                #expect(try paragraph(style, in: compact).alignment == .left)
            }
            #expect(try paragraph(.title, in: full).paragraphSpacing > paragraph(.title, in: compact).paragraphSpacing)
            #expect(try paragraph(.body, in: full).lineSpacing > paragraph(.body, in: compact).lineSpacing)
        }
    }

    @Test func appearanceChangesReuseLayoutWhileReadingPreferencesReflow() {
        let format = ReadingFormat(size: .regular, serif: true, focus: true, dark: false)
        let previous: [ReadingFormat?] = [
            nil,
            .init(size: .regular, serif: true, focus: true, dark: true),
            .init(size: .large, serif: true, focus: true, dark: false),
            .init(size: .regular, serif: false, focus: true, dark: false),
            .init(size: .regular, serif: true, focus: false, dark: false)
        ]
        let reuse = previous.map { format.sharesTypesetting(with: $0) }
        #expect(reuse == [false, true, false, false, false])
    }

    @Test func activeHitWinsOverStoredClipsAndClearsWithoutChangingLinkAttributes() throws {
        let page = sample()
        let original = ReadingFormat(size: .regular, serif: false, focus: true, dark: true).render(page)
        let storage = NSTextStorage(attributedString: original)
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        // AppKit applies fallback fonts to CJK text when it creates the storage.
        storage.ensureAttributesAreFixed(in: NSRange(location: .zero, length: storage.length))
        let baseline = NSAttributedString(attributedString: storage)
        let link = try #require(page.documentLinks.first)
        let url = try #require(original.attribute(.link, at: link.range.location, effectiveRange: nil) as? String)
        let hits = ReadingMatches.find("发布记录", in: page.text, scope: page.searchable).ranges
        try #require(hits.count == 2)
        let first = hits[0], second = hits[1]
        func color(_ key: NSAttributedString.Key, _ range: NSRange) -> NSColor? {
            manager.temporaryAttribute(key, atCharacterIndex: range.location, effectiveRange: nil) as? NSColor
        }
        ReadingHighlight.apply(to: manager, marked: [first], matches: hits, current: first)
        #expect(color(.foregroundColor, first) == NSColor(Ink.accent))
        #expect(color(.backgroundColor, first) == NSColor(Ink.selected))
        let other = try #require(color(.backgroundColor, second))
        ReadingHighlight.apply(to: manager, marked: [first], matches: hits, current: second)
        #expect(color(.foregroundColor, first) == nil)
        #expect(color(.backgroundColor, first) == other)
        #expect(color(.foregroundColor, second) == NSColor(Ink.accent))
        let invalid = NSRange(location: Int.max, length: Int.max)
        ReadingHighlight.apply(to: manager, marked: [first, invalid], matches: [invalid], current: invalid)
        let clip = try #require(color(.backgroundColor, first))
        #expect(clip != other)
        #expect(color(.foregroundColor, second) == nil)
        #expect(color(.backgroundColor, second) == nil)
        #expect(storage.string == page.text)
        #expect(storage.attribute(.link, at: link.range.location, effectiveRange: nil) as? String == url)
        #expect(storage.isEqual(to: baseline))
    }
}
