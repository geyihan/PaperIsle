import SwiftUI
import OSLog

struct DossierTimelinePanel: View {
    private enum Topic: String {
        case history = "时间线", milestones = "里程碑", changes = "排期变更"

        var preview: Int { self == .history ? UI.previewRows : .zero }
        var unit: String { self == .milestones ? "项" : "条" }
        var empty: String { "暂无可核实的" + rawValue + "记录。" }
        func heading(_ total: Int) -> String { "\(rawValue) · \(total) \(unit)" }
        func limit(_ available: Int) -> String {
            let range = self == .milestones ? "前" : "最近"
            return "明细仅列\(range) \(available) \(unit)。"
        }
        func toggle(_ expanded: Bool, _ available: Int) -> String { expanded ? "收起明细" : "展开 \(available) \(unit)" }
    }

    private enum UI {
        typealias Format = PlanReport.Format
        static let previewRows = 3, titleLines = 2
        static let invalid = "档案记录数量不一致，已停止展示时间线。"
        static let due = "截止 ", arrow = " → "
        static let milestones = "先列逾期和其他未完成项，再列已完成项。计划日和截止时间取自当前记录。"

        static func invalidCounts() { ReportPolicy.log.error("Project timeline counts inconsistent") }

        static func history(_ timeline: ProjectDossierTimeline) -> String {
            var text = "按发生时间倒序，含排期变更。当前范围共 \(timeline.taskCount) 项末级任务，使用当前名称。"
            if timeline.undatedCompletions > .zero {
                text += "其中 \(timeline.undatedCompletions) 项完成时间待核，未列完成事件。"
            }
            return text
        }

        static func changes(_ moves: DossierTimelineMoves) -> String {
            var lines = [String]()
            if moves.total > .zero {
                lines.append("涉及 \(moves.affectedTasks) 项任务 · 首次记录排期 \(moves.first) 次 · 重新排期 \(moves.resumed) 次 · 改期 \(moves.rescheduled) 次")
                lines.append("改期含提前 \(moves.earlier) 次、推迟 \(moves.later) 次、同日调整 \(moves.sameDay) 次、撤排 \(moves.removed) 次。")
                lines.append("按自然日逐次累计，提前 \(moves.earlierDays) 天，推迟 \(moves.laterDays) 天。")
            }
            if moves.unknown > .zero { lines.append("另有 \(moves.unknown) 条日期待核，未计入排期变更。") }
            return lines.joined(separator: Format.newline)
        }

        static func event(_ row: ProjectDossierTimeline.Event) -> String {
            let time = Format.date(row.date, time: true)
            guard row.move != nil else { return time }
            let before = row.from.map { Format.date($0) } ?? PlanScope.unscheduled.rawValue
            let after = row.to.map { Format.date($0) } ?? PlanScope.unscheduled.rawValue
            return time + Format.separator + before + arrow + after
        }

        static func milestone(_ row: ProjectDossierTimeline.Milestone) -> String {
            var fields = [row.planned.map { DeliveryUI.planned + Format.date($0) } ?? PlanScope.unscheduled.rawValue]
            if let date = row.due { fields.append(due + Format.date(date, time: true)) }
            if row.done {
                fields.append(row.completed.map { DeliveryUI.finished + Format.date($0, time: true) } ?? DeliveryUI.unknown)
            }
            return fields.joined(separator: Format.separator)
        }

        static func source(_ title: String, _ id: UUID?) -> String {
            guard let id else { return title }
            return title + Format.newline + "任务实例 " + id.uuidString
        }
    }

    let timeline: ProjectDossierTimeline
    @UIState private var expanded = Set<Topic>()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
            if valid {
                section(.history, rows: timeline.events, total: timeline.eventCount,
                        summary: UI.history(timeline), content: event)
                Divider()
                section(.milestones, rows: timeline.milestones, total: timeline.milestoneCount,
                        summary: timeline.milestones.isEmpty ? String() : UI.milestones) { item in
                    let status = item.done ? DeliveryUI.done : (item.overdue ? DeliveryUI.overdue : DeliveryUI.pending)
                    row(status, title: item.title, id: item.id, detail: UI.milestone(item))
                }
                Divider()
                section(.changes, rows: timeline.changes, total: timeline.moves.total,
                        summary: UI.changes(timeline.moves), content: event)
            } else {
                Text(UI.invalid).foregroundStyle(.secondary).onAppear(perform: UI.invalidCounts)
            }
        }
    }

    private var valid: Bool {
        guard (.zero...PlanPolicy.maxItems).contains(timeline.taskCount) else { return false }
        let tasks = Int.zero...timeline.taskCount
        return tasks.contains(timeline.undatedCompletions) && tasks.contains(timeline.milestoneCount) &&
            tasks.contains(timeline.moves.affectedTasks) && timeline.moves.total <= timeline.eventCount &&
            timeline.milestones.count == min(timeline.milestoneCount, ProjectDossierTimeline.milestoneLimit) &&
            timeline.events.count == min(timeline.eventCount, ProjectDossierTimeline.eventLimit) &&
            timeline.changes.count == min(timeline.moves.total, ProjectDossierTimeline.changeLimit)
    }

    private func section<Item: Identifiable, Content: View>(
        _ topic: Topic, rows: [Item], total: Int, summary: String,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        let showingAll = expanded.contains(topic)
        return LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(verbatim: topic.heading(total)).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: MistLayout.gap)
                if rows.count > topic.preview {
                    let action = topic.toggle(showingAll, rows.count)
                    Button(action) {
                        if showingAll { expanded.remove(topic) } else { expanded.insert(topic) }
                    }
                    .controlSize(.small)
                    .accessibilityLabel(topic.rawValue + UI.Format.separator + action)
                }
            }
            if !summary.isEmpty { Text(verbatim: summary).font(.callout).foregroundStyle(.secondary) }
            if total == .zero { Text(topic.empty).foregroundStyle(.secondary) }
            if rows.count < total {
                Text(verbatim: topic.limit(rows.count)).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(rows.prefix(showingAll ? rows.count : topic.preview), content: content)
        }
    }

    private func event(_ item: ProjectDossierTimeline.Event) -> some View {
        row(item.move?.label ?? item.kind.label, title: item.title, id: item.taskID, detail: UI.event(item))
    }

    private func row(_ label: String, title: String, id: UUID?, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
            Text(verbatim: label).font(.callout.weight(.medium)).foregroundStyle(Ink.accent).fixedSize()
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: title).lineLimit(UI.titleLines)
                    .help(Text(verbatim: UI.source(title, id)))
                Text(verbatim: detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
