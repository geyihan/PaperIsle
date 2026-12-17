import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("即时编辑的代码块回车")
struct MarkdownFenceInputTests {
    private enum Sample {
        static let minimum = 3, one = 1
        static let tick = MarkdownFormat.code.rawValue
        static let fence = String(repeating: tick, count: minimum)
        static let long = fence + tick
        static let tilde = "~~~~"
        static let go = "go", shell = "sh", opening = fence + go
        static let language = " C++  ", code = "package main"
        static let quote = "  >\t>  ", indent = "\t  "
        static let lf = "\n", crlf = "\r\n"
        static let endings = [lf, crlf, "\r", "\u{2028}", "\u{2029}"]
        static let before = "𠮷e\u{301}", after = "后面的正文"
        static let invalid = "无效\u{0}正文"
    }
    private typealias S = Sample

    private func edit(_ text: String, at offset: Int? = nil, length: Int = .zero) throws -> MarkdownEdit? {
        try MarkdownFenceInput.edit(in: text, selection: .init(location: offset ?? text.utf16.count, length: length))
    }

    private func inserting(_ input: String, after prefix: String, caret: String) throws -> String {
        let candidate = try edit(input, at: prefix.utf16.count)
        let change = try #require(candidate)
        let output = try change.applying(to: input)
        #expect(change.range == NSRange(location: prefix.utf16.count, length: .zero))
        #expect(change.selection == NSRange(location: caret.utf16.count, length: .zero))
        let inserted = NSRange(location: prefix.utf16.count, length: change.replacement.utf16.count)
        let original = (output as NSString).replacingCharacters(in: inserted, with: "")
        #expect(original.utf8.elementsEqual(input.utf8))
        return output
    }

    @Test("只输入起始围栏和语言，回车后光标位于代码行，末尾仍有正文落点")
    func open() throws {
        for (marker, info) in [(S.fence, S.go), (S.fence, ""), (S.long, S.language), (S.tilde, S.go)] {
            let opener = marker + info
            let caret = opener + S.lf
            let output = try inserting(opener, after: opener, caret: caret)
            #expect(output == caret + S.lf + marker + S.lf)
            let rendered = try LiveMarkdown(output)
            #expect(rendered.lines.map(\.block) == [.fence, .code, .fence, .body])
            #expect(rendered.codeBlocks.count == S.one)
            #expect(rendered.codeBlocks.first?.language == CodeSyntax.language(opener[...]))
            let typed = (output as NSString).replacingCharacters(
                in: NSRange(location: caret.utf16.count, length: .zero), with: S.code
            )
            #expect(typed == caret + S.code + S.lf + marker + S.lf)
        }
    }

    @Test("沿用当前或上一行的换行符、缩进和嵌套引用，保留后续段落")
    func context() throws {
        for ending in S.endings {
            for prefix in [S.indent, S.quote] {
                let head = S.before + ending + prefix + S.opening
                let first = head + ending + prefix
                let expected = first + ending + prefix + S.fence + ending
                #expect(try inserting(head, after: head, caret: first) == expected)
                let input = head + ending + S.after
                #expect(try inserting(input, after: head, caret: first) == expected + S.after)
            }
        }
        let mixed = S.before + S.lf + S.opening
        let result = try inserting(mixed + S.crlf, after: mixed, caret: mixed + S.crlf)
        #expect(result == mixed + S.crlf + S.crlf + S.fence + S.crlf)
    }

    @Test("退出已闭合代码块复用空行或插入一行，保留后文与换行符")
    func exit() throws {
        for ending in S.endings {
            let line = S.opening + ending + S.code
            let block = line + ending + S.fence
            let next = block + ending
            let position = NSRange(location: line.utf16.count, length: .zero)
            for (input, expected) in [(block, next), (next, next),
                                      (next + S.after, next + ending + S.after),
                                      (next + ending + S.after, next + ending + S.after)] {
                let candidate = try MarkdownFenceInput.exit(in: input, selection: position)
                let change = try #require(candidate)
                #expect(try change.applying(to: input) == expected)
                #expect(change.selection == NSRange(location: next.utf16.count, length: .zero))
            }
            #expect(try MarkdownFenceInput.exit(in: line, selection: position) == nil)
            #expect(try MarkdownFenceInput.exit(in: next, selection: NSRange(location: next.utf16.count, length: .zero)) == nil)
            #expect(try MarkdownFenceInput.exit(in: next, selection: (next as NSString).range(of: S.code)) == nil)
        }
    }

    @Test("已有闭合围栏只插入一行，闭合行、代码内容和短围栏交回原生编辑器")
    func paired() throws {
        let opener = S.indent + S.opening
        let body = S.indent + S.code
        let closer = S.indent + S.long
        let input = [opener, body, closer].joined(separator: S.lf)
        let caret = opener + S.lf + S.indent
        let output = try inserting(input, after: opener, caret: caret)
        #expect(output == [caret, body, closer].joined(separator: S.lf))
        #expect(try edit(input) == nil)
        #expect(try edit(S.long + S.lf + S.fence) == nil)
        #expect(try edit(S.opening + S.lf + S.opening) == nil)
        #expect(try edit(S.tilde + S.lf + S.opening) == nil)
        let quoted = S.quote + S.opening
        let paired = quoted + S.lf + S.quote + S.fence
        #expect(try inserting(paired, after: quoted, caret: quoted + S.lf + S.quote)
            == quoted + S.lf + S.quote + S.lf + S.quote + S.fence)
        let literal = [quoted, S.quote + S.fence, S.fence].joined(separator: S.lf)
        #expect(try inserting(S.opening + S.lf + literal, after: S.opening, caret: S.opening + S.lf)
            == S.opening + S.lf + S.lf + literal)
    }

    @Test("在另一个带语言的代码块上方开始输入，后面的代码块仍然独立")
    func sibling() throws {
        let later = [S.after, S.opening, S.code, S.fence].joined(separator: S.lf)
        let caret = S.opening + S.lf
        let output = try inserting(caret + later, after: S.opening, caret: caret)
        #expect(output == caret + S.lf + S.fence + S.lf + later)
        let rendered = try LiveMarkdown(output)
        #expect(rendered.codeBlocks.map(\.language) == [S.go, S.go])
    }

    @Test("下方无语言代码块与本次输入各自闭合，已有结束行不重复闭合")
    func plainSibling() throws {
        let later = [S.after, S.fence, S.code, S.fence, S.before].joined(separator: S.lf)
        let caret = S.opening + S.lf
        let output = try inserting(caret + later, after: S.opening, caret: caret)
        #expect(output == caret + S.lf + S.fence + S.lf + later)
        let plan = try LiveMarkdown(output)
        #expect(plan.codeBlocks.map(\.language) == [S.go, nil])
        #expect(plan.lines.last?.block == .body)
        #expect(try inserting(output, after: S.opening, caret: caret) == caret + S.lf + S.lf + S.fence + S.lf + later)
    }

    @Test("后文连续出现无语言和带语言代码块时，补齐不能错用它们的边界")
    func adjacentBlocks() throws {
        let plain = [S.fence, S.code, S.fence]
        let tagged = [S.fence + S.shell, "ls", S.fence]
        let caret = S.opening + S.lf
        for count in S.one...S.minimum {
            let siblings = Array(repeating: plain, count: count).flatMap { $0 } + tagged
            let later = ([S.after] + siblings).joined(separator: S.lf)
            let result = try inserting(caret + later, after: S.opening, caret: caret)
            #expect(result == caret + S.lf + S.fence + S.lf + later)
            let plan = try LiveMarkdown(result)
            let languages: [String?] = [S.go] + Array(repeating: nil, count: count) + [S.shell]
            #expect(plan.codeBlocks.map(\.language) == languages)
            let paired = caret + ([S.code, S.fence] + siblings).joined(separator: S.lf)
            #expect(try inserting(paired, after: S.opening, caret: caret) == caret + S.lf + paired.dropFirst(caret.count))
        }
    }

    @Test("引用内代码连续回车保留引用层级，不把示例编号当成列表")
    func quotedCode() throws {
        for quote in ["> ", S.quote] {
            let head = quote + S.opening + S.lf + quote + "3. " + S.code
            let tail = S.lf + quote + S.fence + S.lf + S.after
            let caret = head + S.lf + quote
            let output = try inserting(head + tail, after: head, caret: caret)
            #expect(output == caret + tail)
            #expect(try LiveMarkdown(output).lines.map(\.block) == [.fence, .code, .code, .fence, .body])
            let exit = try MarkdownFenceInput.exit(in: output, selection: NSRange(location: caret.utf16.count, length: .zero))
            #expect(try exit?.applying(to: output) == caret + S.lf + quote + S.fence + S.lf + S.lf + S.after)
        }
        let head = "> " + S.opening
        let tail = "\n>  " + S.opening + "\n>  " + S.code + "\n>  " + S.fence
        #expect(try inserting(head + tail, after: head, caret: head + "\n> ") == head + "\n> \n> " + S.fence + tail)
    }

    @Test("保留起始行末空白，退出时沿用结束行的换行符")
    func whitespace() throws {
        let head = S.opening + " \t"
        let input = head + S.crlf + S.after
        let candidate = try edit(input, at: S.opening.utf16.count)
        let change = try #require(candidate)
        #expect(try change.applying(to: input) == head + S.crlf + S.crlf + S.fence + S.crlf + S.after)
        #expect(try edit(S.opening + S.go, at: S.opening.utf16.count) == nil)
        let start = S.opening + S.lf + S.code
        let block = start + S.lf + S.fence + "\r"
        let position = NSRange(location: start.utf16.count, length: .zero)
        let exit = try MarkdownFenceInput.exit(in: block + S.after, selection: position)
        #expect(try exit?.applying(to: block + S.after) == block + "\r" + S.after)
        let spaced = block + " \t" + S.crlf + S.after
        #expect(try MarkdownFenceInput.exit(in: spaced, selection: position)?.replacement == "")
    }

    @Test("行内标记、已有选区、非法字符边界与容量不足都不会产生不完整的自动补齐")
    func invalid() throws {
        for plain in ["", S.after, S.tick + S.tick, S.before + S.opening, S.opening + S.tick,
                      S.opening + S.lf, S.opening + S.fence] {
            #expect(try edit(plain) == nil)
        }
        let body = S.before + S.crlf + S.opening
        #expect(try edit(body, at: NSNotFound) == nil)
        #expect(try edit(body, at: S.one) == nil)
        #expect(try edit(body, at: S.before.utf16.count + S.one) == nil)
        #expect(try edit(body, at: body.utf16.count - S.one) == nil)
        #expect(try edit(body, at: body.utf16.count - S.one, length: S.one) == nil)
        #expect(throws: Problem.self) { try edit(S.invalid) }
        let padding = String(repeating: String(S.after.prefix(S.one)), count: Policy.maxNote - S.opening.count - S.lf.count)
        #expect(throws: Problem.self) { try edit(padding + S.lf + S.opening) }
    }
}
