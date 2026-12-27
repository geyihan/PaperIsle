import Foundation
import IsleCore

/// Text-only conversion. The caller chooses the source dialect explicitly.
/// No file resolution, host call, or implicit creation of missing parents.
struct TaskPaperDocument: Sendable {
    enum Format: String, CaseIterable, Sendable {
        case markdown, taskPaper
        var label: String { self == .markdown ? "Markdown" : "TaskPaper" }
    }
    private enum Syntax {
        static let tab = "\t", space = " ", indent = "  ", newline = "\n"
        static let project = ":", task = "- ", heading = "#"
        static let open = "- [ ] ", checked = "- [x] ", done = "@done"
        static let lineLimit = 2_048
        static let excess = Problem("转换文本超过容量或行数上限，请拆分后重试。")
        static let empty = Problem("没有可转换的项目或任务。")
        static func invalid(_ n: Int) -> Problem { Problem("第 \(n) 行内容或层级不符合格式，无法安全转换。") }
        static func skipped(_ n: Int) -> String { "第 \(n) 行为正文或引用，未作为任务输出。" }
    }
    static let inputLimit = 256 * 1024

    struct Row: Sendable {
        let line: Int
        let position: Int
        let depth: Int
        let heading: Bool
        let fields: TaskPaperFields
        let done: Bool
        var title: String { fields.title }
    }

    let rows: [Row]
    let warnings: [String]

    init(_ text: String, format: Format) throws {
        try Task.checkCancellation()
        guard text.utf8.count <= Self.inputLimit else { throw Syntax.excess }
        try MarkdownPolicy.validate(text)
        // CRLF is one Swift Character. Keep original UTF-16 offsets for both
        // dialects, including text pasted with a Unicode paragraph separator.
        guard text.lazy.filter({ $0.isNewline }).prefix(Syntax.lineLimit).count < Syntax.lineLimit
        else { throw Syntax.excess }
        let source = text as NSString
        var output = [Row](), notes = [String]()
        var stack = [Bool]()
        func add(_ raw: String, line: Int, position: Int, depth: Int, project: Bool, checked: Bool?) throws {
            try Task.checkCancellation()
            guard output.count < SOPOutline.Policy.limit, depth < PlanPolicy.maxDepth else { throw SOPOutline.Policy.full }
            guard depth >= .zero, depth <= stack.count, !raw.clean.isEmpty else { throw Syntax.invalid(line) }
            stack.removeLast(stack.count - depth)
            guard !project || (depth < ReadingPolicy.maxHeadingDepth && stack.last != false)
            else { throw Syntax.invalid(line) }
            let fields = try TaskPaperFields(raw.clean, line: line)
            guard checked != false || !fields.done else {
                throw Problem("第 \(line) 行的未完成勾选框与 @done 冲突，请核实完成状态。")
            }
            notes.append(contentsOf: fields.warnings)
            output.append(Row(line: line, position: position, depth: depth, heading: project,
                              fields: fields, done: checked ?? fields.done))
            stack.append(project)
        }
        switch format {
        case .markdown:
            let parsed = try LiveMarkdown(text)
            var levels = [Int]()
            for (offset, part) in parsed.lines.enumerated() {
                try Task.checkCancellation()
                let n = offset + SOPOutline.Policy.firstLine
                let heading: Bool, checked: Bool?
                switch part.block {
                case .heading(let level):
                    while let prior = levels.last, prior >= level { levels.removeLast() }
                    heading = true
                    checked = nil
                    levels.append(level)
                case .task(let done): heading = false; checked = done
                case .bullet, .ordered: heading = false; checked = nil
                default:
                    if !source.substring(with: part.range).clean.isEmpty {
                        notes.append(Syntax.skipped(n))
                        if stack.count > levels.count { stack.removeLast(stack.count - levels.count) }
                    }
                    continue
                }
                guard let prefix = part.prefix, prefix.location >= part.range.location,
                      NSMaxRange(prefix) <= NSMaxRange(part.range) else { throw Syntax.invalid(n) }
                let indent = source.substring(with: NSRange(part.range.location..<prefix.location))
                guard let depth = MarkdownListIndent.level(indent), !heading || depth == .zero
                else { throw Syntax.invalid(n) }
                let content = source.substring(with: NSRange(NSMaxRange(prefix)..<NSMaxRange(part.range)))
                try add(content, line: n, position: part.range.location,
                        depth: heading ? levels.count - SOPOutline.Policy.firstLine : levels.count + depth,
                        project: heading, checked: checked)
            }
        case .taskPaper:
            var position = Int.zero, n = SOPOutline.Policy.firstLine
            while position < source.length {
                try Task.checkCancellation()
                var end = position, contents = position
                source.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: position, length: .zero))
                guard position < end, end <= source.length, position <= contents, contents <= end else {
                    throw Syntax.invalid(n)
                }
                let raw = source.substring(with: NSRange(position..<contents))
                defer { position = end; n += 1 }
                let content = raw.clean
                guard !content.isEmpty else { continue }
                let prefix = String(raw.prefix { $0.isWhitespace })
                guard let depth = MarkdownListIndent.level(prefix) else { throw Syntax.invalid(n) }
                if content.hasPrefix(Syntax.task) {
                    try add(String(content.dropFirst(Syntax.task.count)), line: n, position: position,
                            depth: depth, project: false, checked: nil)
                } else {
                    let start = TaskPaperFields.attributeStart(in: content)
                    let leading = String(content[..<start]).clean
                    guard leading.hasSuffix(Syntax.project) else { throw Syntax.invalid(n) }
                    let title = String(leading.dropLast(Syntax.project.count))
                    let suffix = start == content.endIndex ? "" : Syntax.space + String(content[start...])
                    try add(title + suffix, line: n, position: position, depth: depth, project: true, checked: nil)
                }
            }
        }
        guard !output.isEmpty else { throw Syntax.empty }
        rows = output
        warnings = notes
    }

    func render(_ format: Format) throws -> String {
        var headings = Int.zero
        var suffixes = [String]()
        let lines = try rows.map { row -> String in
            try Task.checkCancellation()
            let fields = row.fields
            var suffix = fields.suffix
            if format == .taskPaper && row.done && !fields.done {
                suffix = [suffix, Syntax.done].filter { !$0.isEmpty }.joined(separator: Syntax.space)
            }
            if format == .markdown && !row.heading && suffix == Syntax.done { suffix = "" }
            suffixes.append(suffix)
            let tail = suffix.isEmpty ? "" : Syntax.space + suffix
            switch format {
            case .taskPaper:
                let leading = String(repeating: Syntax.tab, count: row.depth)
                return leading + (row.heading ? row.title + Syntax.project : Syntax.task + row.title) + tail
            case .markdown:
                if row.heading {
                    headings = row.depth + SOPOutline.Policy.firstLine
                    return String(repeating: Syntax.heading, count: headings) + Syntax.space + row.title + tail
                }
                // A Markdown heading cannot be closed by simply outdenting a list.
                guard row.depth >= headings else { throw Syntax.invalid(row.line) }
                return String(repeating: Syntax.indent, count: row.depth - headings)
                    + (row.done ? Syntax.checked : Syntax.open) + row.title + tail
            }
        }
        let text = lines.joined(separator: Syntax.newline)
        guard text.utf8.count <= Self.inputLimit else { throw Syntax.excess }
        // An apparent task can turn into a Markdown rule, and an outdent
        // can change the owning project. Never silently change the hierarchy.
        let decoded = try Self(text, format: format)
        guard decoded.rows.count == rows.count else { throw Syntax.invalid(rows.first?.line ?? SOPOutline.Policy.firstLine) }
        for (index, pair) in zip(rows, decoded.rows).enumerated() {
            let (before, after) = pair
            guard before.depth == after.depth, before.heading == after.heading,
                  before.title.utf8.elementsEqual(after.title.utf8), before.done == after.done,
                  suffixes[index].utf8.elementsEqual(after.fields.suffix.utf8),
                  before.fields.tags == after.fields.tags, before.fields.minutes == after.fields.minutes,
                  before.fields.planned == after.fields.planned, before.fields.due == after.fields.due,
                  before.fields.deferred == after.fields.deferred, before.fields.flagged == after.fields.flagged
            else { throw Syntax.invalid(before.line) }
        }
        return text
    }
}
