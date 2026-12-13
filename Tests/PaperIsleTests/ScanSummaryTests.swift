import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ScanSummaryTests {
    @Test func mixedImportShowsBothCompatibilityNotices() throws {
        let home = FileManager.default.temporaryDirectory
        let pdf = home.appending(path: "扫描.PDF")
        let image = home.appending(path: "图片.png")
        let scan = try #require(AttachmentFormat.compatibilityNotice(for: [pdf]))
        let photo = try #require(AttachmentFormat.compatibilityNotice(for: [image]))
        #expect(AttachmentFormat.compatibilityNotice(for: [home.appending(path: "正文.txt")]) == nil)
        #expect(AttachmentFormat.compatibilityNotice(for: [pdf, image, pdf]) == scan + photo)
    }

    @Test func localRecognitionDoesNotBecomeASummaryCitation() throws {
        let scan = Source(name: "内部扫描.PDF", digest: "fixture", segments: [])
        var doc = Document(title: "复核", body: "已核对原件", sources: [scan])
        let fallback = try SummaryEngine.preview(doc)
        #expect(fallback.contains(doc.body))
        #expect(!fallback.contains(scan.name))
        doc.body = ""
        #expect(throws: Problem.self) { try SummaryEngine.preview(doc) }
        doc.sources.append(Source(name: "混合.pdf", digest: "mixed", segments: [
            Segment(locator: "第 3 页", text: "文字层内容")
        ]))
        let text = try SummaryEngine.preview(doc)
        #expect(text.contains("混合.pdf · 第 3 页"))
        #expect(!text.contains(scan.name))
        doc.sources.append(Source(name: "无效.txt", digest: "invalid", segments: []))
        #expect(throws: Problem.self) { try SummaryEngine.preview(doc) }
    }
}
