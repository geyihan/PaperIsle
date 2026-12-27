import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("库内问题与出处契约")
struct LibraryQuestionTests {
    @Test func mixedQueriesKeepVersionsAndNegation() throws {
        let query = try LibraryQuestion("  请问 ＡＰＩ v1.2.03 支持哪些文件格式？  ")
        #expect(query.text == "请问 ＡＰＩ v1.2.03 支持哪些文件格式？")
        #expect(query.tokens.terms == ["api", "v1.2.03", "支持", "文件", "件格", "格式"])
        #expect(query.tokens.numbers == ["v1.2.03"])
        #expect(query.tokens.phrases == ["api", "v1.2.03", "支持", "文件格式"])
        #expect(try LibraryQuestion("哪些服务不支持回退？").tokens.terms.contains("不支"))
        #expect(try LibraryQuestion("What is NOT supported by API?").tokens.terms == ["not", "supported", "api"])
        #expect(try LibraryQuestion("准入是否允许？").tokens.terms == ["准入", "允许"])
    }

    @Test func numbersAreNotSubstringsOrApproximateValues() throws {
        let numbers = try LibraryQuestion("日期 2026-12-27 07:00 0.79.0 -15% +20 0.30ms").tokens.numbers
        #expect(numbers == ["2026-12-27", "07:00", "0.79.0", "-15%", "+20", "0.30ms"])
        #expect(QuestionTerms("猫 10 20.7 v0.79.1").numbers.isDisjoint(with: numbers))
        let actual = QuestionTerms("metAPI APIs api_key & API")
        #expect(actual.terms == ["metapi", "apis", "api_key", "api"])
        #expect(QuestionTerms("API_KEY").terms == ["api_key"])
        #expect(QuestionTerms("API_KEY_2").numbers == ["api_key_2"])
        #expect(QuestionTerms("isn’t supported").terms == ["isn't", "supported"])
        #expect(try LibraryQuestion("目的地在哪里？").tokens.terms == ["目的", "的地"])
        #expect(QuestionTerms("接口  接口").terms == ["接口"])
    }

    @Test func invalidAndRawLimitsAreCheckedBeforeCleaning() throws {
        for raw in ["", "   ", "\n接口", "接口\u{2028}权限", "权限\0", "api\tversion", "？！？", "请问是什么？",
                    "什么时候？", "what is it?", "how many", "A", "哪里", "的", "怎样？", "请问一下几点？",
                    String(repeating: " ", count: Policy.maxQuery) + "API",
                    "A" + String(repeating: "\u{301}", count: ReadingPolicy.maxQueryBytes)] {
            #expect(throws: Problem.self) { try LibraryQuestion(raw) }
        }
        let value = String(repeating: "文", count: Policy.maxQuery)
        #expect(try LibraryQuestion(value).text == value)
        #expect(try LibraryQuestion("tag:资料 folder:外部").text == "tag:资料 folder:外部")
    }

    private func entry(_ file: Source? = nil, pending: Bool = false) -> Entry {
        let document = Document(title: "原始记录", body: "已确认", sources: file.map { [$0] } ?? [])
        let library = Library(id: UUID(), name: "示例", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [document], pendingIdentities: pending ? [document.id: "pending.md"] : [:])
        return Entry(library: library, mode: .local, doc: document)
    }

    @Test func originalAndNoteCannotShareAnAnchor() throws {
        let source = Source(name: "手册.pdf", digest: LibraryFormat.sha(Data("test".utf8)), segments: [.init(locator: "第 3 页", text: "内容")])
        let selected = entry(source)
        let body = try EvidenceOrigin(entry: selected, sourceID: nil)
        let file = try EvidenceOrigin(entry: selected, sourceID: source.id)
        let value = "图🌲e\u{301}"
        let range = NSRange(location: 6, length: value.utf16.count)
        let a = try EvidencePassage(origin: body, segment: nil, locator: nil, range: range, text: value)
        let b = try EvidencePassage(origin: file, segment: 0, locator: "第 3 页", range: range, text: value)
        #expect(a.id != b.id && a.id.key == b.id.key)
        #expect(b.origin.sourceName == "手册.pdf" && b.segment == 0)
        for index: Int? in [nil, -1, 1, Int.max] {
            #expect(throws: Problem.self) { try EvidencePassage(origin: file, segment: index, locator: nil, range: range, text: value) }
        }
        #expect(throws: Problem.self) { try EvidencePassage(origin: body, segment: 0, locator: nil, range: range, text: value) }
    }

    @Test func refusesStaleSourcesAndMalformedRanges() throws {
        let selected = entry()
        let origin = try EvidenceOrigin(entry: selected, sourceID: nil)
        #expect(throws: Problem.self) { try EvidenceOrigin(entry: selected, sourceID: UUID()) }
        #expect(throws: Problem.self) { try EvidenceOrigin(entry: entry(pending: true), sourceID: nil) }
        let bad = Source(name: "../path.pdf", digest: LibraryFormat.sha(Data("demo".utf8)), segments: [.init(locator: "1", text: "内容")])
        #expect(throws: Problem.self) { try EvidenceOrigin(entry: entry(bad), sourceID: bad.id) }
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: 0, length: 0),
                      NSRange(location: 0, length: 1), NSRange(location: 1, length: Int.max),
                      NSRange(location: ReadingPolicy.maxPosition, length: 2)] {
            #expect(throws: Problem.self) {
                try EvidencePassage(origin: origin, segment: nil, locator: nil, range: range, text: "🌲")
            }
        }
        let long = String(repeating: "字", count: QuestionPolicy.maxText + 1)
        #expect(throws: Problem.self) {
            try EvidencePassage(origin: origin, segment: nil, locator: nil,
                                range: NSRange(location: 0, length: long.utf16.count), text: long)
        }
    }
}
