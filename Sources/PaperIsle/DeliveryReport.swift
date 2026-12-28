import Foundation
import IsleCore

struct DeliveryDraft: Codable, Equatable, Sendable {
    enum Audience: String, Codable, Sendable, CaseIterable {
        case external = "对外稿", team = "内部稿"
    }
    struct Selection: Codable, Equatable, Sendable {
        var summary = ""
        var records = Set<UUID>()
        var materials = Set<EntryKey>()
        var showProject = false
        var layout: ReportLayout?

        func validate() throws {
            try layout?.validate()
            try PlanPolicy.check(summary, DeliveryUI.summary, limit: PlanPolicy.maxNote, lines: true, empty: true)
            guard records.count <= PlanPolicy.maxItems, materials.count <= PlanArchivePolicy.maxProjectDocuments
            else { throw ReportPolicy.invalid }
        }
    }

    func validate() throws {
        try external.validate()
        try team.validate()
        guard external.layout?.audience != .team, team.layout?.audience != .external else {
            throw ReportLayout.Labels.invalid
        }
    }

    var audience = Audience.external
    var external = Selection()
    var team = Selection(showProject: true)
    var selection: Selection {
        get { audience == .external ? external : team }
        set {
            if audience == .external { external = newValue }
            else { team = newValue }
        }
    }
}

enum DeliveryUI {
    static let title = "项目交付报告", icon = "doc.text.magnifyingglass"
    static let team = "项目交付报告（内部）"
    static let summary = "交付说明", project = "显示项目名"
    static let results = "任务与成果", sources = "交付资料", overview = "项目概况"
    static let missing = "资料不可用", link = "项目关联", pending = "未完成", overdue = "已逾期"
    static let milestone = "里程碑", done = "已完成", unknown = "完成时间待核"
    static let planned = "计划 ", finished = "完成 ", changes = "改期 ", minutes = " 分钟"
    static let seconds = " 秒", unitGap = " ", unrecorded = "未记录"
    static let estimate = "预计 ", actual = "实际 ", bullet = "- "
    static let mode = "受众", preview = "交付预览", back = "核对来源"
    static let noWork = "选择要交付的任务、资料，或填写交付说明。"
    static let empty = Problem(noWork)
    static let stale = "来源已变化，已停止预览与输出。可从本机草稿取回手写说明。"
    static let boundary = "按当前计划中可核对的全周期末级任务统计，含临时任务。工时为累计值，未记录不按零计算。"
    static let hint = "对外仅包含勾选的名称、任务状态、完成日期和手写内容。请核对文字中是否有私人信息。"
    static let teamHint = "内部稿包含全项目统计、选中任务的工时和选中资料的本机链接。"
    static let confirm = "已核对本稿内容与来源，允许输出"
    static let mixed = "包含多来源，请核对后允许输出"
    static let close = "关闭", copy = "复制", export = "导出 Markdown", note = "转为笔记"
    static let saved = "已导出", copied = "已复制", failure = "报告输出失败。"
    static let field = "筛选任务或资料", clear = "清空选择", height: CGFloat = 88
    static let metricsWidth: CGFloat = 296
    static let status = "最近同步 "
    static let size = CGSize(width: 700, height: 510)
    static let gap: CGFloat = 10
    static let heading = "## "
    static func taskCount(_ count: Int) -> String { "关联任务 \(count) 项" }
    static func progress(_ totals: DeliveryTotals) -> String {
        "共 \(totals.count) 项，完成 \(totals.completed) 项，完成时间待核 \(totals.undated) 项，未完成 \(totals.pending) 项，其中逾期 \(totals.overdue) 项。里程碑 \(totals.milestones) 项。"
    }
    static func actualDuration(_ value: Int) -> String {
        let (whole, remainder) = value.quotientAndRemainder(dividingBy: PlanWorkPolicy.secondsPerMinute)
        if remainder == .zero { return String(whole) + minutes }
        let prefix = whole > .zero ? String(whole) + minutes + unitGap : ""
        return prefix + String(remainder) + seconds
    }
    static func coverage(_ label: String, _ sum: Int, _ count: Int, _ total: Int) -> String {
        coverage(label, duration: String(sum) + minutes, count, total)
    }
    static func coverage(_ label: String, duration: String, _ count: Int, _ total: Int) -> String {
        label + (count == .zero ? unrecorded : duration) + "（覆盖 \(count)/\(total)）"
    }
}

extension ProjectDelivery {
    func report(_ draft: DeliveryDraft, asOf date: Date) throws -> PlanReport {
        typealias UI = DeliveryUI
        typealias F = PlanReport.Format
        try PlanPolicy.validateDate(date)
        let selected = draft.selection
        try draft.validate()
        let internalUse = draft.audience == .team
        let layout = selected.layout
        var writer = PlanReport.Writer(layout: layout, audience: draft.audience)
        if !internalUse { writer.begin(.summary) }
        if selected.showProject { try writer.append(ClippingMarkdown.literal(name) + F.paragraph) }
        if internalUse {
            if layout == nil { try writer.append(UI.heading + UI.overview + F.paragraph) }
            try writer.append(UI.boundary + F.paragraph)
            try writer.append(UI.progress(totals) + F.paragraph)
            try writer.append(UI.coverage(UI.actual, duration: UI.actualDuration(totals.actualSeconds),
                                          totals.actualCount, totals.count) + F.separator)
            try writer.append(UI.coverage(UI.estimate, totals.estimatedMinutes, totals.estimatedCount, totals.count) + F.paragraph)
        } else if selected.summary.clean.isEmpty && selected.records.isEmpty && selected.materials.isEmpty {
            throw UI.empty
        }
        if !selected.summary.clean.isEmpty {
            writer.begin(.summary)
            if layout == nil { try writer.append(UI.heading + UI.summary + F.paragraph) }
            for line in selected.summary.components(separatedBy: F.newline) {
                try writer.append(ClippingMarkdown.literal(line) + F.newline)
            }
            try writer.append(F.newline)
        }
        var remaining = selected.records
        if !remaining.isEmpty {
            writer.begin(.results)
            if layout == nil { try writer.append(UI.heading + UI.results + F.paragraph) }
            for row in records {
                try Task.checkCancellation()
                if remaining.isEmpty { break }
                guard remaining.remove(row.id) != nil else { continue }
                var fields = [ClippingMarkdown.literal(row.title)]
                if row.milestone { fields.append(UI.milestone) }
                if let completed = row.completed { fields.append(UI.finished + F.date(completed)) }
                else if row.done { fields.append(UI.unknown) }
                else { fields.append(row.overdue ? UI.overdue : UI.pending) }
                if internalUse {
                    fields.append(row.origin.label)
                    if row.extra { fields.append(F.temporary) }
                    if let plan = row.planned { fields.append(UI.planned + F.date(plan)) }
                    if let seconds = row.actualSeconds { fields.append(UI.actual + UI.actualDuration(seconds)) }
                    if let estimate = row.estimate { fields.append(UI.estimate + String(estimate) + UI.minutes) }
                    if row.rescheduled > .zero { fields.append(UI.changes + String(row.rescheduled)) }
                }
                try writer.append(UI.bullet + fields.joined(separator: F.separator) + F.newline)
            }
            try writer.append(F.newline)
        }
        var keys = selected.materials
        if !keys.isEmpty {
            writer.begin(.materials)
            if layout == nil { try writer.append(UI.heading + UI.sources + F.paragraph) }
            for material in materials {
                try Task.checkCancellation()
                if keys.isEmpty { break }
                guard keys.remove(material.id) != nil else { continue }
                guard let title = material.title, let url = URL(string: material.id.link) else { throw ReportPolicy.stale }
                if internalUse {
                    let text = try WorkDayReport.documentLink(.init(title: title, url: url), key: material.id)
                    try writer.append(text + F.paragraph)
                } else {
                    try writer.append(UI.bullet + ClippingMarkdown.literal(title) + F.newline)
                }
            }
        }
        guard keys.isEmpty, remaining.isEmpty else { throw ReportPolicy.stale }
        return try writer.finish(title: (internalUse ? UI.team : UI.title) + F.separator + F.date(date))
    }
}
