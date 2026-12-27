import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机语义资源与文字回退")
struct SemanticEncoderTests {
    private typealias Encoder = SemanticEncoder

    @Test func usesOneModelPerLanguageAndPreservesText() throws {
        var loaded = [Encoder.Language]()
        var inputs = [String]()
        let encoder = Encoder(detect: { $0.hasPrefix("文") ? .simplifiedChinese : .english }) { language in
            loaded.append(language)
            return .init(revision: 1, dimension: 2) { text in
                inputs.append(text)
                return [1, 0]
            }
        }
        let a = try encoder.encode("文档\n内容")
        let b = try encoder.encode("文档归档")
        let c = try encoder.encode("Project notes")
        #expect(loaded == [.simplifiedChinese, .english])
        #expect(inputs == ["文档 内容", "文档归档", "Project notes"])
        #expect(a.text == "文档\n内容")
        #expect(a.similarity(to: b) == 1)
        #expect(a.similarity(to: c) == nil)
        #expect(a.fallback == nil)
    }

    @Test func unavailableStillMatchesLiteral() throws {
        var attempts = 0
        let encoder = Encoder(detect: { _ in .english }, load: { _ in attempts += 1; return nil })
        let q = try encoder.encode("PROJECT")
        let result = try encoder.encode("Later project notes")
        #expect(attempts == 1)
        #expect(q.fallback == .unavailable)
        #expect(result.contains(q))
        #expect(result.similarity(to: q) == nil)
        #expect(!q.contains(result))
    }

    @Test func shortMixedOrUnknownTextNeverLoadsModel() throws {
        let encoder = Encoder(detect: { _ in .english }, load: { _ in
            Issue.record("不适用的语种不应加载模型")
            return nil
        })
        for value in ["汉", "A", "123", "计划 Project", "中文内容", "πρόγραμμα", "a\u{0}b"] {
            #expect(try encoder.encode(value).fallback == .unsuitableText)
        }
        let unknown = Encoder(detect: { _ in nil }, load: { _ in Issue.record("语言未识别"); return nil })
        #expect(try unknown.encode("未知语种").fallback == .unsuitableText)
        for raw in ["", " \n ", String(repeating: "x", count: SemanticPolicy.maxPassageCharacters + 1),
                    "a" + String(repeating: "\u{301}", count: SemanticPolicy.maxPassageBytes)] {
            #expect(throws: Problem.self) { try encoder.encode(raw) }
        }
    }

    @Test func corruptResourcesDoNotPretendToMatch() throws {
        for output: [Double]? in [nil, [1], [0, 0], [1, .infinity], [.nan, 0]] {
            let encoder = Encoder(detect: { _ in .traditionalChinese }) { _ in
                .init(revision: 3, dimension: 2, vector: { _ in output })
            }
            let sample = try encoder.encode("資料歸檔")
            #expect(sample.fallback == .invalidOutput)
            #expect(sample.similarity(to: sample) == nil)
        }
        for size in [0, -1, SemanticPolicy.maxDimensions + 1] {
            let encoder = Encoder(detect: { _ in .english }) { _ in
                .init(revision: 1, dimension: size) { _ in Issue.record("无效维度"); return nil }
            }
            #expect(try encoder.encode("Project").fallback == .invalidOutput)
        }
    }

    @Test func cancelledDuringEncoding() async {
        let task = Task {
            let encoder = Encoder(detect: { _ in .english }) { _ in
                .init(revision: 1, dimension: 2) { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return [1, 0]
                }
            }
            return try encoder.encode("Project")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
