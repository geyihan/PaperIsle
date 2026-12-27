import Foundation
import IsleCore

/// Only invoked for an explicitly selected, saved Markdown document. Offsets
/// identify nodes within one exact source revision, never across revisions.
struct SOPOutline: Sendable {
    enum Policy {
        static let limit = OmniBatch.Policy.limit
        static let firstLine = 1
        static let field = "步骤名称"
        static func inlineAttribute(_ line: Int) -> Problem {
            Problem("第 \(line) 行的行内格式影响任务属性。请把属性放到标题末尾的纯文本中。")
        }
        static func conflict(_ line: Int) -> Problem {
            Problem("第 \(line) 行的未完成勾选框与 @done 冲突，请核实完成状态。")
        }
        static let empty = Problem("没有可导入的列表步骤。已勾选的分支和空标题组不会导入。")
        static let invalid = Problem("大纲包含空步骤、无效缩进或缺少上级的步骤。请核对来源。")
        static let full = Problem("大纲最多包含 \(limit) 个分组和步骤，层级不能超过 \(PlanPolicy.maxDepth) 层。")
    }

    struct Node: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable { case heading, step }
        let id: Int
        let line: Int
        let parentID: Int?
        let depth: Int
        let title: String
        let kind: Kind
        var done = false
        var skipped = false
    }

    let nodes: [Node]
    let inspectionNodes: [Node]
    let excludedSteps: Int
    let edition: Data
    private let source: String

    func matches(_ text: String) -> Bool {
        source.utf8.elementsEqual(text.utf8)
    }

    init(_ text: String, inspecting: Bool = false) throws {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(text)
        let parsed = try LiveMarkdown(text)
        let original = text as NSString
        var all = [Node]()
        var headings = [(level: Int, index: Int)]()
        var includedHeadings = Set<Int>()
        var steps = [Int]()
        var skipped = Int.zero
        // Keep the complete tree until all descendants are known. A checked
        // parent excludes its branch, but does not complete each descendant.
        func append(_ row: LiveMarkdown.Line, line: Int, kind: Node.Kind, parent: Int?, depth: Int) throws -> Int {
            guard all.count < Policy.limit, depth < PlanPolicy.maxDepth else { throw Policy.full }
            let (title, done) = try Self.inspectedLabel(for: row, in: original, line: line)
            let ancestor = parent.map { all[$0] }
            let node = Node(id: row.range.location, line: line, parentID: ancestor?.id,
                            depth: depth, title: title, kind: kind, done: done,
                            skipped: done || ancestor?.skipped == true)
            let index = all.count
            all.append(node)
            return index
        }
        for (index, row) in parsed.lines.enumerated() {
            try Task.checkCancellation()
            let line = index + Policy.firstLine
            switch row.block {
            case .heading(let level):
                steps.removeAll(keepingCapacity: true)
                while let last = headings.last, last.level >= level { headings.removeLast() }
                let group = try append(row, line: line, kind: .heading, parent: headings.last?.index,
                                       depth: headings.count)
                headings.append((level, group))
            case .bullet, .ordered, .task:
                guard let prefix = row.prefix else { throw Policy.invalid }
                let spaces = original.substring(with: NSRange(row.range.location..<prefix.location))
                guard let indent = MarkdownListIndent.level(spaces), indent <= steps.count else {
                    throw Policy.invalid
                }
                steps.removeLast(steps.count - indent)
                let step = try append(row, line: line, kind: .step, parent: steps.last ?? headings.last?.index,
                                      depth: headings.count + indent)
                steps.append(step)
                if all[step].skipped {
                    skipped += 1
                } else {
                    for group in headings { includedHeadings.insert(group.index) }
                }
            case .body:
                if !original.substring(with: row.range).clean.isEmpty { steps.removeAll(keepingCapacity: true) }
            case .quote, .fence, .code, .rule:
                steps.removeAll(keepingCapacity: true)
            }
        }
        for index in all.indices where all[index].kind == .heading && !includedHeadings.contains(index) {
            all[index].skipped = true
        }
        let available = all.filter { !$0.skipped }
        guard !available.isEmpty || (inspecting && !all.isEmpty) else { throw Policy.empty }
        nodes = available
        inspectionNodes = all
        excludedSteps = skipped
        source = text
        edition = SOPBinding.edition(text)
    }

    /// Only an explicit completion attribute changes ordinary Markdown. Keep
    /// all other attributes in the label used by existing source bindings.
    private static func inspectedLabel(for row: LiveMarkdown.Line, in text: NSString,
                                       line: Int) throws -> (String, Bool) {
        let title = try label(for: row, in: text)
        // Markdown emphasis, code and links may hide a token boundary.
        // Never turn a displayed example into a flag, date or completion.
        if !row.spans.isEmpty, let prefix = row.prefix {
            let raw = text.substring(with: NSRange(NSMaxRange(prefix)..<NSMaxRange(row.range))).clean
            let original = raw[TaskPaperFields.attributeStart(in: raw)...]
            let visible = title[TaskPaperFields.attributeStart(in: title)...]
            guard original.utf8.elementsEqual(visible.utf8) else { throw Policy.inlineAttribute(line) }
        }
        let checked = row.block == .task(true)
        let marker = #/(?i)(?:^|\s)@done(?=\s|\(|$)/#
        guard title.firstMatch(of: marker) != nil,
              text.substring(with: row.range).firstMatch(of: marker) != nil else { return (title, checked) }
        let fields = try TaskPaperFields(title, line: line)
        guard let label = fields.labelWithoutCompletion else { return (title, checked) }
        guard row.block != .task(false) else { throw Policy.conflict(line) }
        return (label, true)
    }

    /// Strip inline delimiters and link destinations exactly as in the editor's
    /// title outline. Preserve the visible label and original UTF-16 positions.
    private static func label(for row: LiveMarkdown.Line, in text: NSString) throws -> String {
        guard let prefix = row.prefix else { throw Policy.invalid }
        var visible = IndexSet(integersIn: NSMaxRange(prefix)..<NSMaxRange(row.range))
        for span in row.spans {
            try Task.checkCancellation()
            visible.remove(integersIn: span.range.location..<span.content.location)
            visible.remove(integersIn: NSMaxRange(span.content)..<NSMaxRange(span.range))
        }
        let label = visible.rangeView.map { text.substring(with: NSRange($0)) }.joined().clean
        guard !label.isEmpty else { throw Policy.invalid }
        try PlanPolicy.checkInput(label, Policy.field, limit: PlanPolicy.maxTitle)
        return label
    }
}
