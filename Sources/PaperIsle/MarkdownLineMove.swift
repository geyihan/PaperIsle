import Foundation

internal enum MarkdownLineMove {
    private struct Line {
        let start, contentEnd, end: Int
        var content: NSRange { NSRange(location: start, length: contentEnd - start) }
        var sep: NSRange { NSRange(location: contentEnd, length: end - contentEnd) }
    }

    static func edit(in text: String, line: NSRange, before: Int) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.check(line, in: text)
        try MarkdownPolicy.check(NSRange(location: before, length: 0), in: text)
        let body = text as NSString
        guard line.length > 0 else { throw MarkdownPolicy.stale }
        let lines = Self.lines(in: body)
        guard let src = lines.firstIndex(where: { $0.content == line }) else { throw MarkdownPolicy.stale }
        let ins: Int
        if before == body.length { ins = lines.count }
        else if let target = lines.firstIndex(where: { $0.start == before }) { ins = target }
        else { throw MarkdownPolicy.stale }
        if ins == src || ins == src + 1 { return nil }
        let dst = ins > src ? ins - 1 : ins
        var order = Array(lines.indices)
        let moved = order.remove(at: src)
        order.insert(moved, at: dst)
        var (low, high) = (min(src, dst), max(src, dst))
        while low <= high && same(lines[low].content, lines[order[low]].content, in: body) { low += 1 }
        while high >= low && same(lines[high].content, lines[order[high]].content, in: body) { high -= 1 }
        guard low <= high else { return nil }
        var replacement = ""
        for i in low...high {
            replacement += body.substring(with: lines[order[i]].content)
            if i < high { replacement += body.substring(with: lines[i].sep) }
        }
        var cursor = 0
        for i in 0...dst {
            cursor += lines[order[i]].content.length + (i < dst ? lines[i].sep.length : 0)
        }
        let range = NSRange(location: lines[low].start, length: lines[high].contentEnd - lines[low].start)
        let edit = MarkdownEdit(range: range, replacement: replacement, selection: NSRange(location: cursor, length: 0))
        _ = try edit.applying(to: text)
        return edit
    }

    private static func lines(in body: NSString) -> [Line] {
        var result = [Line]()
        var start = Int.zero
        while start < body.length {
            var end = start, content = start
            body.getLineStart(nil, end: &end, contentsEnd: &content, for: .init(location: start, length: .zero))
            guard end > start, content >= start, content <= end else { return [] }
            result.append(Line(start: start, contentEnd: content, end: end))
            start = end
        }
        return result
    }

    private static func same(_ a: NSRange, _ b: NSRange, in body: NSString) -> Bool {
        if a == b { return true }
        guard a.length == b.length else { return false }
        return (0..<a.length).allSatisfy { body.character(at: a.location + $0) == body.character(at: b.location + $0) }
    }
}
