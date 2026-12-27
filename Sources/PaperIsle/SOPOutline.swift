import Foundation
import IsleCore

/// Only invoked for an explicitly selected, saved Markdown document. Offsets
/// identify nodes within one exact source revision, never across revisions.
struct SOPOutline: Sendable {
    enum Policy {
        static let limit = OmniBatch.Policy.limit
        static let firstLine = 1
        static let field = "步骤名称"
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
    }

    let nodes: [Node]
    let excludedSteps: Int
    private let source: String

    func matches(_ text: String) -> Bool {
        source.utf8.elementsEqual(text.utf8)
    }

    init(_ text: String) throws {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(text)
        let parsed = try LiveMarkdown(text)
        let original = text as NSString
        var output = [Node]()
        var headings = [(level: Int, node: Node)]()
        var emitted = Set<Int>()
        // A nil parent in the list stack marks an entire completed branch.
        var steps = [Int?]()
        var skipped = Int.zero
        func append(_ node: Node) throws {
            guard output.count < Policy.limit, node.depth < PlanPolicy.maxDepth else { throw Policy.full }
            output.append(node)
        }
        for (index, row) in parsed.lines.enumerated() {
            try Task.checkCancellation()
            let line = index + Policy.firstLine
            switch row.block {
            case .heading(let level):
                steps.removeAll(keepingCapacity: true)
                while let last = headings.last, last.level >= level { headings.removeLast() }
                let title = try Self.label(for: row, in: original)
                let node = Node(id: row.range.location, line: line, parentID: headings.last?.node.id,
                                depth: headings.count, title: title, kind: .heading)
                headings.append((level, node))
            case .bullet, .ordered, .task:
                guard let prefix = row.prefix else { throw Policy.invalid }
                let spaces = original.substring(with: NSRange(row.range.location..<prefix.location))
                guard let indent = MarkdownListIndent.level(spaces), indent <= steps.count else {
                    throw Policy.invalid
                }
                steps.removeLast(steps.count - indent)
                guard headings.count + indent < PlanPolicy.maxDepth else { throw Policy.full }
                if row.block == .task(true) || steps.last == .some(nil) {
                    skipped += 1
                    steps.append(nil)
                    continue
                }
                for heading in headings where emitted.insert(heading.node.id).inserted {
                    try append(heading.node)
                }
                let node = Node(id: row.range.location, line: line, parentID: steps.last ?? headings.last?.node.id,
                                depth: headings.count + indent, title: try Self.label(for: row, in: original), kind: .step)
                try append(node)
                steps.append(node.id)
            case .body:
                if !original.substring(with: row.range).clean.isEmpty { steps.removeAll(keepingCapacity: true) }
            case .quote, .fence, .code, .rule:
                steps.removeAll(keepingCapacity: true)
            }
        }
        guard !output.isEmpty else { throw Policy.empty }
        nodes = output
        excludedSteps = skipped
        source = text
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
