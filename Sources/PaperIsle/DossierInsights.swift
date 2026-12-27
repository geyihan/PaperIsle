import Foundation
import IsleCore
import OSLog

/// Read-only, in-memory evidence for a single verified dossier. No draft, export
/// or persistence representation. The task index is the delivery outline order.
struct ProjectDossierInsights: Sendable {
    enum Topic: String, CaseIterable, Sendable {
        case delivery = "已核实交付"
        case schedule = "排期与改期"
        case risk = "风险与待核项"
        case decision = "会议决策"
        case material = "关联资料"
        case milestone = "里程碑"
        case next = "下一步"
    }

    struct Item: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let topic: Topic
            let offset: Int
        }
        let id: ID
        let text: String
        let source: String
    }

    struct Section: Identifiable, Sendable {
        let topic: Topic
        let items: [Item]
        var title: String { topic.rawValue }
        var id: Topic { topic }
    }

    static let sectionLimit = 4
    let coverage: String
    let sections: [Section]

    static func build(input: DeliveryInput, delivery: ProjectDelivery, history: ProjectDossierHistory,
                      timeline: ProjectDossierTimeline, decisions: ProjectDossierDecisions) throws -> Self {
        try Task.checkCancellation()
        try input.context.validate()
        try PlanPolicy.validateDate(input.opened)
        try PlanPolicy.validateDate(input.synced)
        let totals = delivery.totals, current = history.current
        guard input.context.kind == .project, let project = input.context.filter.projectID,
              input.context.zone == TimeZone.current.identifier, input.context.date <= input.opened,
              delivery.projectID == project, delivery.projectFilter == input.context.filter,
              current.date == input.opened, current.synced == input.synced,
              current.total == totals.count, current.completed == totals.completed, current.pending == totals.pending,
              current.milestones == totals.milestones, current.undated == totals.undated, current.overdue == totals.overdue,
              delivery.records.count <= PlanPolicy.maxItems, totals.count == delivery.records.count,
              timeline.taskCount == totals.count, timeline.milestoneCount == totals.milestones,
              timeline.undatedCompletions == totals.undated,
              decisions.rows.count <= MeetingNotePolicy.maxEntries,
              decisions.documents.count == decisions.rows.count + decisions.materials.count,
              decisions.unavailable >= .zero, decisions.unavailable <= delivery.materials.count,
              decisions.documents.count <= delivery.materials.count - decisions.unavailable,
              Set(delivery.materials.map(\.id)).isSuperset(of: decisions.documents.keys)
        else { throw ReportPolicy.stale }

        var result = Summary()
        result.notes = Labels.coverage(input, delivery, history)
        let positions = try result.tasks(delivery, input: input, moves: timeline.moves)
        try result.timeline(timeline, records: delivery.records, positions: positions)
        try result.documents(decisions, project: project, linked: delivery.materials.count)
        try Task.checkCancellation()
        let sections = Topic.allCases.compactMap { topic in
            result.groups[topic].map { Section(topic: topic, items: $0) }
        }
        if sections.isEmpty { result.notes.append(Labels.empty) }
        if result.hidden { result.notes.append(Labels.hidden) }
        if !result.omitted.isEmpty { result.notes.append(Labels.truncated(result.omitted)) }
        ReportPolicy.log.debug("Prepared dossier insights, sections=\(sections.count, privacy: .public), tasks=\(totals.count, privacy: .public)")
        return Self(coverage: result.notes.joined(separator: PlanReport.Format.newline), sections: sections)
    }
}

private extension ProjectDossierInsights {
    typealias Record = ProjectDelivery.Record
    typealias Evidence = DossierInsightsEvidence

    enum Labels {
        static let titleLimit = 64, decisionLimit = 144, first = 1, scheduleSummaryRows = 1
        static let hidden = "部分文字含链接、路径或不适合摘要展示的内容，已隐藏。"
        static let withheld = "（文字已隐藏）"
        static let empty = "当前范围没有可核实的摘要条目。"
        static let excerpt = "长文字仅显示节选"
        static let movements = "项目时间线 · 已核实排期记录"
        static let noDate = "未排期"
        static let missingHistory = "尚无已确认快照，无法比较历史变化。"
        static let partialHistory = "更早的快照已截断。"
        static let membership = "成员已变化，完成数差异不能视为新增交付。"
        static let separator = PlanReport.Format.separator

        static func coverage(_ input: DeliveryInput, _ delivery: ProjectDelivery,
                             _ history: ProjectDossierHistory) -> [String] {
            let when = PlanReport.Format.date(input.opened, time: true)
            let sync = PlanReport.Format.date(input.synced, time: true)
            var notes = [
                "\(input.context.filter.sources.label) · 截至 \(when) · 上次同步 \(sync)",
                "末级任务（含临时）" + DeliveryUI.progress(delivery.totals)
            ]
            if delivery.parents > .zero || delivery.missing > .zero || delivery.cancelled > .zero {
                notes.append("未计入父任务 \(delivery.parents) 项、缺失 \(delivery.missing) 项、已取消 \(delivery.cancelled) 项。")
            }
            if let start = history.coverageStart {
                notes.append("自 \(Evidence.day(start)) 起保留 \(history.snapshots.count) 份已确认快照，仅比较观察时点。")
                if let diff = history.difference {
                    notes.append(diff.membersChanged ? membership :
                        "与上次快照相比，可核实完成由 \(diff.before.completed) 项变为 \(diff.after.completed) 项，逾期由 \(diff.before.overdue) 项变为 \(diff.after.overdue) 项。")
                }
            } else { notes.append(missingHistory) }
            if history.truncated { notes.append(partialHistory) }
            return notes
        }

        static func truncated(_ details: [String]) -> String {
            "摘要已截断（\(details.joined(separator: PlanReport.Format.union))）。"
        }

        static func reference(_ row: Record, _ index: Int) -> String {
            let source = "\(row.origin.label) · 末级任务 \(index + first)"
            switch row.followUp {
            case .current: return source
            case .historical: return source + separator + "历史实例"
            case .closedProject: return source + separator + "项目已结束"
            }
        }

        static func excludedFromFollowUp(_ count: Int) -> String {
            "全周期统计中有 \(count) 项未完成或完成时间待核的记录属于历史实例或已结束项目，未列入当前风险和下一步。"
        }

        static func next(_ row: Record, title: String) -> String {
            if row.overdue { return "核对「\(title)」逾期原因，确认新的交付安排" }
            if row.done { return "核对「\(title)」的实际完成时间" }
            if row.milestone { return "确认里程碑「\(title)」的验收条件与进度" }
            if let day = row.planned { return "核对「\(title)」在 \(Evidence.day(day)) 的计划与当前进度" }
            return "确认「\(title)」的优先级与计划日期"
        }

        static func schedule(_ moves: DossierTimelineMoves) -> String {
            "改期 \(moves.rescheduled) 次，推迟 \(moves.later) 次、提前 \(moves.earlier) 次、同日调整 \(moves.sameDay) 次、撤排 \(moves.removed) 次。"
                + "另有首次记录排期 \(moves.first) 次、重新排期 \(moves.resumed) 次。"
        }

        static func unknownMoves(_ count: Int) -> String {
            "另有 \(count) 条排期记录时间或日期待核，未计入改期。"
        }

        static func documentCoverage(_ source: ProjectDossierDecisions, linked: Int) -> String {
            var result = "已核实 \(source.materials.count) 份资料、\(source.rows.count) 篇含决策的纪要。"
            let empty = linked - source.documents.count - source.unavailable
            if empty > .zero { result += "另有 \(empty) 篇纪要未提取到决策。" }
            if source.unavailable > .zero { result += "有 \(source.unavailable) 份关联资料或纪要无法核实。" }
            return result
        }

        static func decision(_ title: String, index: Int, line: Int) -> String {
            "纪要 \(index + first)「\(title)」第 \(line) 行"
        }

        static func material(_ row: ProjectDelivery.Material, index: Int) -> String {
            let link = row.project ? DeliveryUI.link : "任务关联"
            return "\(link) · 资料 \(index + first)"
        }

        static func fraction(_ topic: Topic, shown: Int, total: Int) -> String {
            "\(topic.rawValue) \(shown)/\(total)"
        }

        static func status(_ row: Record) -> String {
            if row.done { return row.completed.map { DeliveryUI.finished + Evidence.day($0) } ?? DeliveryUI.unknown }
            return row.overdue ? DeliveryUI.overdue : DeliveryUI.pending
        }

        static func change(_ event: ProjectDossierTimeline.Event, kind: DossierTimelineMoves.Kind) -> String {
            let days = [event.from, event.to].map { $0.map(Evidence.day) ?? noDate }
            return kind.label + separator + days.joined(separator: " → ")
        }
    }

    struct Summary {
        var notes = [String]()
        var groups = [Topic: [Item]]()
        var omitted = [String]()
        var hidden = false

        mutating func excerpt(_ value: String, limit: Int = Labels.titleLimit) -> String {
            guard let text = Evidence.excerpt(value, limit: limit) else {
                hidden = true
                return Labels.withheld
            }
            if text.hasPrefix(Evidence.excerptPrefix), !omitted.contains(Labels.excerpt) {
                omitted.append(Labels.excerpt)
            }
            return text
        }

        mutating func add(_ topic: Topic, text: String, source: String) {
            let position = groups[topic]?.count ?? .zero
            guard position < sectionLimit else { return }
            let id = Item.ID(topic: topic, offset: position)
            groups[topic, default: []].append(Item(id: id, text: text, source: source))
        }

        mutating func limit(_ topic: Topic, total: Int, excluding: Int = .zero) {
            let shown = (groups[topic]?.count ?? .zero) - excluding
            if shown < total { omitted.append(Labels.fraction(topic, shown: shown, total: total)) }
        }

        // Keep the original ordinals even when ordering examples by date or urgency.
        // A task contributes to totals once. Risks and actions reference that same row.
        mutating func tasks(_ page: ProjectDelivery, input: DeliveryInput,
                            moves: DossierTimelineMoves) throws -> [UUID: Int] {
            let records = page.records
            var positions = [UUID: Int](), finished = [Int](), open = [Int](), undated = [Int]()
            var rescheduled = Int.zero
            for (index, row) in records.enumerated() {
                try Task.checkCancellation()
                guard input.context.filter.sources.includes(row.origin),
                      positions.updateValue(index, forKey: row.id) == nil else { throw ReportPolicy.stale }
                rescheduled += row.rescheduled
                if !row.done { open.append(index) }
                else if let date = row.completed, date <= input.opened { finished.append(index) }
                else { undated.append(index) }
            }
            let overdueCount = open.lazy.filter { records[$0].overdue }.count
            guard finished.count == page.totals.completed, open.count == page.totals.pending,
                  undated.count == page.totals.undated, overdueCount == page.totals.overdue,
                  rescheduled == moves.rescheduled else { throw ReportPolicy.stale }

            // Establish the full observation first. Filtering follow-ups cannot
            // change the delivery counts, the recorded history or row ordinals.
            let candidates = open.count + undated.count
            open.removeAll { records[$0].followUp != .current }
            undated.removeAll { records[$0].followUp != .current }
            let excluded = candidates - open.count - undated.count
            if excluded > .zero { notes.append(Labels.excludedFromFollowUp(excluded)) }
            try finished.sort { left, right in
                try Task.checkCancellation()
                return (records[left].completed ?? .distantPast) > (records[right].completed ?? .distantPast)
            }
            try open.sort { left, right in
                try Task.checkCancellation()
                let a = records[left], b = records[right]
                if a.overdue != b.overdue { return a.overdue }
                if a.milestone != b.milestone { return a.milestone }
                return (a.planned ?? .distantFuture) < (b.planned ?? .distantFuture)
            }
            let overdue = open.prefix { records[$0].overdue }
            let risks = Array(overdue) + undated
            let actions = risks + Array(open.dropFirst(overdue.count))
            for (topic, indices) in [(Topic.delivery, finished), (.risk, risks), (.next, actions)] {
                for index in indices.prefix(sectionLimit) {
                    let row = records[index], title = excerpt(row.title)
                    let text = topic == .next ? Labels.next(row, title: title) : title
                    add(topic, text: text, source: Labels.reference(row, index) + Labels.separator + Labels.status(row))
                }
                limit(topic, total: indices.count)
            }
            return positions
        }

        mutating func timeline(_ timeline: ProjectDossierTimeline, records: [Record],
                               positions: [UUID: Int]) throws {
            let moves = timeline.moves
            if moves.unknown > .zero {
                notes.append(Labels.unknownMoves(moves.unknown))
            }
            if moves.total > .zero {
                add(.schedule, text: Labels.schedule(moves), source: Labels.movements)
                for change in timeline.changes.prefix(sectionLimit - Labels.scheduleSummaryRows) {
                    try Task.checkCancellation()
                    guard let id = change.taskID, let index = positions[id], let kind = change.move
                    else { throw ReportPolicy.stale }
                    let row = records[index], title = excerpt(row.title)
                    let text = title + Labels.separator + Labels.change(change, kind: kind)
                    add(.schedule, text: text, source: Labels.reference(row, index) + Labels.separator + Evidence.day(change.date))
                }
                limit(.schedule, total: moves.total, excluding: Labels.scheduleSummaryRows)
            }
            for milestone in timeline.milestones.prefix(sectionLimit) {
                try Task.checkCancellation()
                guard let index = positions[milestone.id], records[index].milestone else { throw ReportPolicy.stale }
                let row = records[index], title = excerpt(row.title)
                var source = [Labels.reference(row, index), Labels.status(row)]
                if let plan = milestone.planned { source.append(DeliveryUI.planned + Evidence.day(plan)) }
                add(.milestone, text: title, source: source.joined(separator: Labels.separator))
            }
            limit(.milestone, total: timeline.milestoneCount)
        }

        // Only the already-authorized, saved editions are eligible here. Never
        // inspect the delivery's raw references, task notes or document bodies.
        mutating func documents(_ decisions: ProjectDossierDecisions, project: String, linked: Int) throws {
            var count = Int.zero
            for (index, note) in decisions.rows.enumerated() {
                try Task.checkCancellation()
                guard note.projectIDs == [project], decisions.documents[note.id] != nil, !note.decisions.isEmpty,
                      note.decisions.count <= MeetingActionPolicy.limit else { throw ReportPolicy.stale }
                let remaining = max(.zero, sectionLimit - count)
                count += note.decisions.count
                for decision in note.decisions.prefix(remaining) {
                    guard decision.line > .zero else { throw ReportPolicy.stale }
                    let name = excerpt(note.title)
                    let text = excerpt(decision.text, limit: Labels.decisionLimit)
                    let source = Labels.decision(name, index: index, line: decision.line)
                    add(.decision, text: text, source: source)
                }
            }
            limit(.decision, total: count)
            for (index, material) in decisions.materials.prefix(sectionLimit).enumerated() {
                try Task.checkCancellation()
                guard let title = material.title, decisions.documents[material.id] != nil else { throw ReportPolicy.stale }
                let name = excerpt(title)
                add(.material, text: name, source: Labels.material(material, index: index))
            }
            limit(.material, total: decisions.materials.count)
            notes.append(Labels.documentCoverage(decisions, linked: linked))
        }
    }
}
