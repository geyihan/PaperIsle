import Foundation
import IsleCore

/// The on-screen wrap-up and exported report use the same immutable rows and totals.
enum DayReportText {
    static let name = "个人日报", preview = "预览个人日报", source = "本机计划快照"
    static let scope = "按所选日期和当前筛选生成，适用于学习、工作和个人安排。"
    static let hideUnavailable = "已隐藏暂不可用任务", selectedCustomer = "已限定客户"
    static let completed = "当天完成", planned = "计划内已完成", unfinished = "仍待完成"
    static let unknown = "完成时间未知", elsewhere = "其他日期完成"
    static let estimate = "计划内估时", recorded = "完成项累计用时"
    static let noEstimate = "未估时", noRecord = "未记录", extra = "临时"
    static let unplanned = "未排期", scheduled = "排期 ", completedAt = "完成 ", due = "截止 "
    static let timeNote = "累计用时可能跨天，仅汇总当天完成且记录了用时的任务。"

    static func count(_ number: Int) -> String { "\(number) 项" }
    static func ratio(_ number: Int, _ total: Int) -> String {
        total > .zero ? "\(number)/\(total) 项" : PlanCalendarLayout.valueMissing
    }
    static func selected(_ count: Int, group: PlanGroup) -> String {
        count == .zero ? PlanReport.Format.all + group.label : "已筛选 \(count) 个\(group.label)"
    }
    static func completions(_ data: DayRoutineModel.EveningSnapshot) -> String {
        let same = data.completedToday.count - data.catchUp - data.early - data.unscheduled
        return "当天完成中，按当日排期完成 \(same) 项、跨日补完 \(data.catchUp) 项、提前完成 \(data.early) 项、未排期 \(data.unscheduled) 项。"
    }
    static func progress(_ data: DayRoutineModel.EveningSnapshot) -> String {
        var parts = ["当天排期中，其他日期完成 \(data.completedElsewhere.count) 项",
                     "完成时间未知 \(data.unknownCompletions.count) 项"]
        if data.plan.unplanned > .zero {
            parts.append("临时任务完成 " + ratio(data.plan.extras, data.plan.unplanned))
        }
        return parts.joined(separator: PlanReport.Format.separator)
    }
    static func times(_ data: DayRoutineModel.EveningSnapshot) -> String {
        let planned = data.plan.total > .zero
            ? "\(estimate) \(data.estimateText)（已估 \(ratio(data.estimatedCount, data.plan.total))）"
            : estimate + PlanReport.Format.space + PlanCalendarLayout.valueMissing
        let actual = !data.completedToday.isEmpty
            ? "\(recorded) \(data.recordedText)（已录 \(ratio(data.recordedCount, data.completedToday.count))）"
            : recorded + PlanReport.Format.space + PlanCalendarLayout.valueMissing
        return [planned, actual].joined(separator: PlanReport.Format.separator)
    }
}

extension DayRoutineModel.EveningSnapshot {
    private typealias Copy = DayReportText
    private typealias Format = PlanReport.Format

    var estimateText: String {
        estimatedCount == .zero ? Copy.noEstimate : PlanTimeModel.formatMinutes(totalEstimatedMinutes)
    }
    var recordedText: String {
        recordedCount == .zero ? Copy.noRecord : PlanTimeModel.formatMinutes(totalActualMinutes)
    }
    var scopeText: String {
        var labels = [filter.customer?.sources.label ?? filter.source?.label ?? Format.scope,
                      Copy.selected(filter.selected.count, group: group)]
        if workRestricted { labels.append(Format.workScope) }
        if filter.customer != nil { labels.append(Copy.selectedCustomer) }
        if filter.hideUnavailable && filter.scope != .review { labels.append(Copy.hideUnavailable) }
        return labels.joined(separator: Format.separator)
    }

    func personalReport() throws -> PlanReport {
        try PlanPolicy.validateDate(day)
        guard hasTasks else { throw Format.empty }
        let title = Copy.name + Format.separator + Format.date(day)
        var writer = PlanReport.Writer()
        try writer.append(Copy.source + Format.separator + scopeText + Format.paragraph)
        let headline = [Copy.planned + Format.space + Copy.ratio(plan.finished, plan.total),
                        Copy.completed + Format.space + Copy.count(completedToday.count),
                        Copy.unfinished + Format.space + Copy.count(remainingToday.count)]
        try writer.append(headline.joined(separator: Format.separator) + Format.paragraph)
        for line in [Copy.completions(self), Copy.progress(self), Copy.times(self), Copy.timeNote] {
            try writer.append(MarkdownFormat.list.rawValue + line + Format.newline)
        }

        // These four sections are disjoint. No notes, document paths, source IDs
        // or change reasons are included in the personal export.
        let sections = [(Copy.completed, completedToday), (Copy.unfinished, remainingToday),
                        (Copy.elsewhere, completedElsewhere), (Copy.unknown, unknownCompletions)]
        for (label, items) in sections where !items.isEmpty {
            try writer.append(Format.newline + MarkdownFormat.section.rawValue + label + Format.paragraph)
            for item in items {
                try Task.checkCancellation()
                try item.validate()
                var fields = [ClippingMarkdown.literal(item.title), item.origin.label]
                if item.extra { fields.append(Copy.extra) }
                if item.isUnfinished { fields.append(item.status.label) }
                fields.append(item.planned.map { Copy.scheduled + Format.date($0) } ?? Copy.unplanned)
                if let completed = item.completed {
                    fields.append(Copy.completedAt + Format.date(completed, time: true))
                } else if item.isUnfinished, let due = item.due {
                    fields.append(Copy.due + Format.date(due, time: true))
                }
                try writer.append(MarkdownFormat.list.rawValue + fields.joined(separator: Format.separator) + Format.newline)
            }
        }
        return try writer.finish(title: title)
    }
}
