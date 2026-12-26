import Foundation
import Testing
@testable import PaperIsle

struct MarkdownLineMoveTests {
    @Test func chinese() throws {
        let text = "前言\n![封面](封面.png)\n正文\n结尾"
        let ns = text as NSString
        let line = ns.range(of: "![封面](封面.png)")
        let target = ns.range(of: "结尾").location
        let edit = try #require(try MarkdownLineMove.edit(in: text, line: line, before: target))
        #expect(edit.range == NSRange(location: line.location, length: target - 1 - line.location))
        #expect(try edit.applying(to: text) == "前言\n正文\n![封面](封面.png)\n结尾")
        #expect(edit.selection == NSRange(location: ("前言\n正文\n![封面](封面.png)" as NSString).length, length: 0))
    }

    @Test func emoji() throws {
        let text = "a\n![😀](p.png)\n👍🏽\nz"
        let ns = text as NSString
        let line = ns.range(of: "![😀](p.png)"), fam = ns.range(of: "👍🏽")
        let edit = try #require(try MarkdownLineMove.edit(in: text, line: line, before: ns.range(of: "z").location))
        let end = fam.location + fam.length
        #expect(edit.range == NSRange(location: line.location, length: end - line.location))
        #expect(try edit.applying(to: text) == "a\n👍🏽\n![😀](p.png)\nz")
        #expect(edit.selection == NSRange(location: end, length: 0))
        let zwj = "a\n![😀](p.png)\nb\u{200D}c\nz"
        let zns = zwj as NSString
        #expect(throws: (any Error).self) { try MarkdownLineMove.edit(in: zwj, line: zns.range(of: "![😀](p.png)"), before: zns.range(of: "z").location) }
    }

    @Test func mixedLineEndings() throws {
        let text = "a\r\n![i](x)\nb\rc\r\n"
        let ns = text as NSString
        let line = ns.range(of: "![i](x)")
        let e1 = try #require(try MarkdownLineMove.edit(in: text, line: line, before: ns.length))
        #expect(e1.range == NSRange(location: line.location, length: ns.length - 2 - line.location))
        #expect(try e1.applying(to: text) == "a\r\nb\nc\r![i](x)\r\n")
        #expect(e1.selection == NSRange(location: ns.length - 2, length: 0))
        let plain = "a\r\n![i](x)\nb"
        let pns = plain as NSString
        let e2 = try #require(try MarkdownLineMove.edit(in: plain, line: pns.range(of: "![i](x)"), before: pns.length))
        #expect(try e2.applying(to: plain) == "a\r\nb\n![i](x)")
        #expect(e2.selection == NSRange(location: pns.length, length: 0))
    }

    @Test func headTailAndNoOp() throws {
        let text = "![1](a)\nmid\n![2](b)\n"
        let ns = text as NSString
        let first = ns.range(of: "![1](a)"), last = ns.range(of: "![2](b)")
        let toEnd = try #require(try MarkdownLineMove.edit(in: text, line: first, before: ns.length))
        #expect(try toEnd.applying(to: text) == "mid\n![2](b)\n![1](a)\n")
        #expect(toEnd.selection == NSRange(location: ns.length - 1, length: 0))
        let toStart = try #require(try MarkdownLineMove.edit(in: text, line: last, before: 0))
        #expect(try toStart.applying(to: text) == "![2](b)\n![1](a)\nmid\n")
        #expect(toStart.selection == NSRange(location: last.length, length: 0))
        #expect(try MarkdownLineMove.edit(in: text, line: first, before: 0) == nil)
        #expect(try MarkdownLineMove.edit(in: text, line: first, before: ns.range(of: "mid").location) == nil)
        #expect(try MarkdownLineMove.edit(in: text, line: last, before: ns.length) == nil)
        let dup = "![1](a)\n![1](a)\n", skip = "![1](a)\nmid\n![1](a)"
        #expect(try MarkdownLineMove.edit(in: dup, line: NSRange(location: 0, length: 7), before: 16) == nil)
        let se = try #require(try MarkdownLineMove.edit(in: skip, line: NSRange(location: 0, length: 7), before: 19))
        #expect(se.range == NSRange(location: 0, length: 11))
        #expect(try se.applying(to: skip) == "mid\n![1](a)\n![1](a)")
    }

    @Test func invalidAndOverflow() {
        let text = "a\r\n![😀](x)\nb"
        let valid = (text as NSString).range(of: "![😀](x)")
        let badLines = [NSRange(location: -1, length: 1), NSRange(location: Int.max, length: 1),
                        NSRange(location: 3, length: Int.max), NSRange(location: NSNotFound, length: 0),
                        NSRange(location: 3, length: 0), NSRange(location: 3, length: 2),
                        NSRange(location: 3, length: valid.length + 1)]
        for bad in badLines {
            #expect(throws: (any Error).self) { try MarkdownLineMove.edit(in: text, line: bad, before: 0) }
        }
        for bad in [-1, Int.max, 2, 4, 6] {
            #expect(throws: (any Error).self) { try MarkdownLineMove.edit(in: text, line: valid, before: bad) }
        }
    }
}
