import Foundation
import Testing
@testable import IsleCore

struct OCRRecordTests {
    private let digest = LibraryFormat.sha(Data("测试".utf8))

    @Test func validatedDecodingPreservesSparsePagesWithoutReindexing() throws {
        let pages = [OCRPage(number: 2, text: "第一行\n第二行"), OCRPage(number: 4, text: "English text")]
        let record = try OCRRecord(digest: digest, kind: .pdf, pageCount: 5, pages: pages)
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(OCRRecord.self, from: data) == record)
        var values = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(values["kind"] as? String == "pdf")
        let corrupt: [(String, Any)] = [
            ("digest", digest.uppercased()), ("digest", "bad"), ("kind", "other"),
            ("pageCount", -1), ("pageCount", Policy.maxPages + 1), ("pageCount", 1),
            ("pages", [["number": 4, "text": "未修剪 "]]),
            ("pages", [["number": 0, "text": "越界"]]),
            ("pages", [["number": 4, "text": "一"], ["number": 2, "text": "二"]])
        ]
        for (key, invalid) in corrupt {
            let prior = values.updateValue(invalid, forKey: key)
            let changed = try JSONSerialization.data(withJSONObject: values)
            #expect(throws: Error.self) { try JSONDecoder().decode(OCRRecord.self, from: changed) }
            values[key] = prior
        }
    }

    @Test func unsupportedKindsMissingTextDuplicateAndOutOfRangePagesAreRejected() throws {
        let item = OCRPage(number: 1, text: "有效")
        for kind in [AttachmentFormat.Kind.text, .slides, .word, .workbook] {
            #expect(throws: Problem.self) { try OCRRecord(digest: digest, kind: kind, pageCount: 1, pages: [item]) }
        }
        for list in [[item, item], [OCRPage(number: 3, text: "超限")], [OCRPage(number: 2, text: "")],
                     [OCRPage(number: 1, text: " \t")], [OCRPage(number: 1, text: "异常\u{0000}字符")]] {
            #expect(throws: Problem.self) { try OCRRecord(digest: digest, kind: .image, pageCount: 2, pages: list) }
        }
    }

    @Test func characterAndByteBudgetsAreCumulative() throws {
        let all = OCRPage(number: 1, text: String(repeating: "文", count: Policy.maxText))
        let extra = OCRPage(number: 2, text: "一")
        let record = try OCRRecord(digest: digest, kind: .image, pageCount: 2, pages: [all])
        try record.validate()
        #expect(throws: Problem.self) {
            try OCRRecord(digest: digest, kind: .image, pageCount: 2, pages: [all, extra])
        }
        let oversized = OCRPage(number: 1, text: String(repeating: "e\u{0301}\u{0301}", count: Policy.maxText))
        #expect(oversized.text.utf8.count > Policy.maxRecord)
        #expect(throws: Problem.self) {
            try OCRRecord(digest: digest, kind: .image, pageCount: 1, pages: [oversized])
        }
    }
}
