import Foundation

enum CustomerBriefingAgenda {
    // A stalled project is represented by an open task. Its date describes the
    // project, so the prompt must not claim that the task itself was idle.
    private static let topics: [(kind: CustomerBriefing.Kind, prompt: @Sendable (String) -> String)] = [
        (.overdue, { "核对「\($0)」逾期的原因，商定新期限" }),
        (.stalled, { "结合「\($0)」核对项目进展，明确下一步" }),
        (.waiting, { "核对「\($0)」的等待状态，商定跟进时间" }),
        (.pending, { "商定「\($0)」的优先级和分工" }),
        (.completed, { "回顾「\($0)」的成果，收集反馈" })
    ]

    static func build(from sections: [CustomerBriefing.Section]) throws -> [CustomerBriefing.Row] {
        try Task.checkCancellation()
        guard sections.count <= topics.count else { throw PlanPolicy.invalid }
        var groups = [CustomerBriefing.Kind: [CustomerBriefing.Row]]()
        for section in sections {
            guard section.kind != .agenda, section.rows.count <= PlanPolicy.maxItems,
                  groups.updateValue(section.rows, forKey: section.kind) == nil
            else { throw PlanPolicy.invalid }
        }

        // Reserve the first suggestion from each group before the caller applies
        // its display limit. Keep the highest-priority evidence for each task.
        var seen = Set<UUID>()
        var first = [CustomerBriefing.Row](), remaining = [CustomerBriefing.Row]()
        for topic in topics {
            guard let rows = groups[topic.kind] else { continue }
            var represented = false
            for row in rows {
                try Task.checkCancellation()
                guard !row.isHistorical, seen.insert(row.id).inserted else { continue }
                guard seen.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
                let suggestion = row.replacingTitle(topic.prompt(row.title))
                if represented {
                    remaining.append(suggestion)
                } else {
                    first.append(suggestion)
                    represented = true
                }
            }
        }
        return first + remaining
    }
}
