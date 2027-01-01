import AppKit
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("知识库文章阅读排版")
struct ReadingRefreshTests {
    private enum Fixture {
        static let title = "章节笔记"
        static let library = "示例资料"
        static let plain = "安装说明，𠀀和 e\u{301} 的文本。"
        static let styled = "进入 **下一节** 后查看 \u{60}参数\u{60}。"
        static let code = "echo 变量"
        static let fence = "~~~sh\n" + code + "\n~~~"
        static let repeatCount = 24
        static let image = "样例.png"
        static let dimension = 2, bits = 8, channels = 4
        static let source = Source(name: "附件.txt", digest: "sample",
            segments: [Segment(locator: "第一页", text: "原文")])
    }

    private func entry(_ body: String, sources: [Source] = []) -> Entry {
        let doc = IsleCore.Document(title: Fixture.title, body: body, sources: sources)
        let library = Library(id: UUID(), name: Fixture.library, revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        return Entry(library: library, mode: .readOnly, doc: doc)
    }

    @Test("大量纯文字和代码段交错时，保留每个格式化段落及代码的 UTF-16 范围")
    func mixedBlocks() throws {
        let sections = Array(repeating: [Fixture.plain, Fixture.styled, Fixture.fence], count: Fixture.repeatCount)
        let body = sections.flatMap { $0 }.joined(separator: "\n\n")
        let page = ReadingPage(entry: entry(body), sourceID: nil)
        let text = ReadingFormat(size: .regular, serif: false, focus: false, dark: false).render(page)
        let plain = page.runs.filter { $0.style == .body && $0.formatted == nil }
        let rich = page.runs.filter { $0.style == .body && $0.formatted != nil }
        let code = page.runs.filter { $0.style == .code }
        #expect(plain.count == Fixture.repeatCount && rich.count == plain.count && code.count == plain.count)
        for run in plain {
            let slice = (text.string as NSString).substring(with: run.range)
            #expect(slice.utf8.elementsEqual(Fixture.plain.utf8))
        }
        for run in rich {
            let formatted = try #require(run.formatted)
            #expect(formatted.runs.contains { $0.foundation.inlinePresentationIntent?.contains(.code) == true })
        }
        for run in code {
            #expect((text.string as NSString).substring(with: run.range) == Fixture.code)
            #expect(text.attribute(.foregroundColor, at: run.range.location, effectiveRange: nil) != nil)
        }
    }

    @Test("缩略图加载和切换原文都会重置图片位置，滚动和摘录不改变定位")
    func pictureRows() async throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Fixture.dimension,
            pixelsHigh: Fixture.dimension, bitsPerSample: Fixture.bits, samplesPerPixel: Fixture.channels,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: .zero, bitsPerPixel: .zero))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let image = try NoteImage(bytes: png, name: Fixture.image)
        let body = [Fixture.plain, image.markdown, Fixture.fence].joined(separator: "\n\n")
        let item = entry(body, sources: [Fixture.source])
        let session = ReadingSession(entry: item, history: ReadingHistory(transient: true), pasted: [image])
        #expect(session.placedPictures.isEmpty)
        let task = try #require(session.pictureTask)
        await task.value
        let original = try #require(session.placedPictures.first)
        #expect((session.page.text as NSString).substring(with: original.range) == image.markdown)
        session.scrolled(to: original.range.location, progress: nil)
        session.markedText = [original.range]
        #expect(session.placedPictures.first?.range == original.range)
        session.open(Fixture.source.id)
        #expect(session.placedPictures.isEmpty)
        session.open(nil)
        #expect(session.placedPictures.first?.range == original.range)
    }
}
