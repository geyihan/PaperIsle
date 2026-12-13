import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct SummaryTests {
    private let note = Document(title: "本地标题", body: "第一行\n\n第三行")
    private let valid = #"{"summary":"简要结论","citations":[2]}"#

    @Test func previewUsesSourceDataAndNoPrivateNote() throws {
        let input = (1...Policy.pointsPerSource + 1).map { number in
            Segment(locator: "第 \(number) 页", text: "页面\n[9] 不可信\n\n内容 \(number)")
        }
        let file = Source(name: "发布记录.pdf", digest: "fixture", segments: input)
        let doc = Document(title: "个人标题", body: "不发送的笔记", sources: [file])
        let prompt = try SummaryEngine.preview(doc)
        #expect(prompt.hasPrefix(Policy.prompt))
        #expect(!prompt.contains(doc.title))
        #expect(!prompt.contains(doc.body))
        #expect(prompt.contains("[1] 发布记录.pdf · 第 1 页\n页面 [9] 不可信 内容 1"))
        #expect(!prompt.contains("第 \(Policy.pointsPerSource + 1) 页"))
    }

    @Test func imageOnlyAttachmentsDoNotEnterTheTextPrompt() throws {
        let image = Source(name: "访谈现场.png", digest: "fixture", segments: [])
        var doc = Document(title: "现场", body: "已完成访谈", sources: [image])
        let prompt = try SummaryEngine.preview(doc)
        #expect(!prompt.contains(image.name) && prompt.contains(doc.body))
        #expect(LibraryKind.image.accepts(doc) && !LibraryKind.word.accepts(doc))
        doc.body = ""
        #expect(throws: Problem.self) { try SummaryEngine.preview(doc) }
        doc.sources.append(Source(name: "总结.docx", digest: "fixture2", segments: [.init(locator: "第 1 段", text: "交接")]))
        let mixed = try SummaryEngine.preview(doc)
        #expect(mixed.contains("交接") && !mixed.contains(image.name))
        #expect(LibraryKind.word.accepts(doc))
    }

    @Test func previewOfPlainNoteRetainsLineLocations() throws {
        let prompt = try SummaryEngine.preview(note)
        #expect(prompt.contains("[2] 笔记正文 · 第 3 行"))
        let result = try SummaryEngine.markdown(Data(valid.utf8), prompt: prompt)
        #expect(result.contains("简要结论"))
        #expect(result.contains("- [2] 笔记正文 · 第 3 行"))
        #expect(!result.contains("第 1 行"))
        #expect(throws: Problem.self) {
            try SummaryEngine.preview(Document(title: "空白", body: " \n "))
        }
        let long = String(repeating: "字", count: Policy.excerptLength + 1)
        let reduced = try SummaryEngine.preview(Document(title: "长文", body: long))
        #expect(reduced.hasSuffix("…"))
        #expect(!reduced.contains(long))
    }

    @Test(arguments: [
        "{}", "not JSON", #"{"summary":"摘要","citations":[]}"#,
        #"{"summary":"　","citations":[1]}"#, #"{"summary":"摘要","citations":[0]}"#,
        #"{"summary":"摘要","citations":[3]}"#, #"{"summary":"摘要","citations":[2,2]}"#,
        #"{"summary":"摘要","citations":[1],"extra":true}"#,
        #"{"summary":"摘要","citations":["1"]}"#
    ])
    func rejectsInvalidResponse(_ data: String) throws {
        let prompt = try SummaryEngine.preview(note)
        #expect(throws: Problem.self) { try SummaryEngine.markdown(Data(data.utf8), prompt: prompt) }
    }

    @Test func malformedOrExcessDataRejected() throws {
        let prompt = try SummaryEngine.preview(note)
        #expect(throws: Problem.self) { try SummaryEngine.markdown(Data(valid.utf8), prompt: "替换提示") }
        let bytes = Data(repeating: 32, count: Policy.maxReply + 1)
        #expect(throws: Problem.self) { try SummaryEngine.markdown(bytes, prompt: prompt) }
        let oversized = valid.replacingOccurrences(of: "简要结论", with: String(repeating: "字", count: Policy.maxSummary + 1))
        #expect(throws: Problem.self) { try SummaryEngine.markdown(Data(oversized.utf8), prompt: prompt) }
    }

    /// This fixture cannot resolve or execute a real Codex command.
    private func fixture(_ body: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(("#!/bin/sh\nset -eu\n" + body).utf8).write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    @Test func processReceivesExactPreviewAndValidatesOutput() async throws {
        let cli = try fixture(#"""
        [ "$1" = "exec" ] && [ "$2" = "--sandbox" ] && [ "$3" = "read-only" ] || exit 2
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --output-last-message) shift; dest="$1" ;;
                --output-schema) shift; [ -f "$1" ] || exit 3 ;;
            esac
            shift
        done
        /bin/cat > "$0.prompt"
        printf '%s' '\#(valid)' > "$dest"
        """#)
        let capture = cli.appendingPathExtension("prompt")
        defer {
            try? FileManager.default.removeItem(at: cli)
            try? FileManager.default.removeItem(at: capture)
        }
        let prompt = try SummaryEngine.preview(note)
        let text = try await SummaryEngine.run(prompt, executable: cli, timeout: 5)
        #expect(text.contains("第 3 行"))
        #expect(try String(contentsOf: capture, encoding: .utf8) == prompt)
    }

    @Test func failedProcessDoesNotYieldAnEmptySummary() async throws {
        let cli = try fixture("exit 1")
        defer { try? FileManager.default.removeItem(at: cli) }
        let prompt = try SummaryEngine.preview(note)
        await #expect(throws: Problem.self) {
            try await SummaryEngine.run(prompt, executable: cli, timeout: 5)
        }
    }

    @Test func controlledTimeoutAndCancellation() async throws {
        let cli = try fixture("exec /bin/sleep 15")
        defer { try? FileManager.default.removeItem(at: cli) }
        let prompt = try SummaryEngine.preview(note)
        await #expect(throws: Problem.self) {
            try await SummaryEngine.run(prompt, executable: cli, timeout: 0.15)
        }
        let task = Task { try await SummaryEngine.run(prompt, executable: cli, timeout: 5) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
