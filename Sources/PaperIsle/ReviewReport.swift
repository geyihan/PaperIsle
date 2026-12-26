import Foundation
import IsleCore

enum ReviewUI {
    static let title = "智能周复盘", scope = "按当前工作范围核对本机与关联任务"
    static let appendix = "系统整理文字（待核对，统计以上方原始记录为准）"
    static let consent = "已核对本次复盘的范围和素材，允许输出或交给系统写作"
    static let reasons = "附本周改期原因", notes = "附快照复盘文字", pending = "列出本周仍未完成的任务"
    static let writing = "系统写作…", restore = "返回规则稿", stage = "挑选下周任务…"
    static let unavailable = "未保存周快照，无法核对当时的完成率。"
    static let rules = "仅核对当前可见且仍能匹配的执行实例。实际完成按完成日，改期按发生日。"
    static let current = "本周计划且完成", archived = "快照计划内完成", actual = "本周实际完成"
    static let moved = "本周改期", held = "本周仍未完成", subsequent = "下周已排"
    static let late = "超期完成", conflicts = "下周已超过截止日"
    static let noPlan = "没有可核对的期内计划，无法计算完成率。"
    static let checkDates = "先处理截止冲突，相关任务已从下周可选项中排除。"
    static let reviewMoves = "可核对本周改期原因，再决定是否转入下周。"
    static let reviewPending = "仍有本周计划未完成，可逐项选择下周安排。"
    static let scheduled = "下周排期来自当前副本，未确认的候选任务不计入。"
    static let stale = "快照文字已不可用，请重新核对复盘范围。"
}

extension PlanReport {
    func withReviewText(_ text: String) throws -> PlanReport {
        let appendix = try ReportWritingRequest.render(text, to: self)
        var writer = PlanReport.Writer()
        try writer.append(body + Format.paragraph)
        try writer.append(MarkdownFormat.section.rawValue + ReviewUI.appendix + Format.paragraph)
        try writer.append(appendix.body)
        return try writer.finish(title: title)
    }
}

extension WeekInsights {
    private typealias UI = ReviewUI
    private typealias F = PlanReport.Format

    var canSchedule: Bool { facts.period.now < facts.period.end && !candidates.allSatisfy { conflicts.contains($0.id) } }

    func report(draft: PeriodDraft, layout: ReportLayout?) throws -> PlanReport {
        try Task.checkCancellation()
        try draft.validate(for: .retrospective)
        try layout?.validate()
        let period = facts.period
        guard period.unit == .week, period.calendar.timeZone == .current,
              let last = period.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: period.end) else {
            throw ReportPolicy.stale
        }
        let title = UI.title + F.separator + F.date(period.start) + PeriodUI.range + F.date(last)
        var writer = PlanReport.Writer(layout: layout)
        if layout != nil { try writer.append(title + F.paragraph) }
        try writer.append(UI.rules + F.paragraph)
        if let snapshot {
            try writer.append(UI.archived + " \(snapshot.finished)/\(snapshot.total)" + F.separator + snapshot.rate + F.paragraph)
        } else { try writer.append(UI.unavailable + F.paragraph) }
        let indicators = [UI.current + " \(facts.finished)/\(facts.planned)", facts.rate,
                          UI.actual + " \(facts.completed.count)", PeriodUI.carry + " \(facts.carried)",
                          PeriodUI.noPlan + " \(facts.unscheduled)", UI.late + " \(facts.late)"]
        try writer.append(indicators.joined(separator: F.separator) + F.paragraph)
        let review = [UI.held + " \(remaining.count)", UI.moved + " \(moves.count)",
                      UI.subsequent + " \(facts.upcoming.count)", UI.conflicts + " \(conflicts.count)"]
        try writer.append(review.joined(separator: F.separator) + F.paragraph)
        if facts.planned == .zero { try writer.append(UI.noPlan + F.paragraph) }
        if !conflicts.isEmpty { try writer.append(UI.checkDates + F.paragraph) }
        if !moves.isEmpty { try writer.append(UI.reviewMoves + F.paragraph) }
        else if canSchedule { try writer.append(UI.reviewPending + F.paragraph) }

        func begin(_ field: ReportLayout.Field) throws {
            writer.begin(field)
            if layout == nil { try writer.append(F.paragraph + MarkdownFormat.section.rawValue + field.label + F.paragraph) }
        }
        func line(_ text: String) throws {
            for chunk in text.components(separatedBy: F.newline) {
                try writer.append(ClippingMarkdown.literal(chunk) + F.newline)
            }
        }
        func tasks(_ tasks: [PlanItem]) throws {
            for item in tasks {
                try Task.checkCancellation()
                try writer.append(MarkdownFormat.list.rawValue + item.origin.label + F.separator)
                try line(item.title)
            }
        }
        if !draft.summary.clean.isEmpty {
            try begin(.summary)
            try line(draft.summary)
        }
        let highlights = draft.highlights ?? []
        let chosen = facts.completed.filter { highlights.contains($0.reviewIdentity) }
        guard chosen.count == highlights.count else { throw ReportPolicy.stale }
        if !chosen.isEmpty {
            try begin(.results)
            try tasks(chosen)
        }
        if draft.includeOverdue == true && !remaining.isEmpty {
            try begin(.overdue)
            try tasks(remaining)
        }
        if draft.includeMoves && !moves.isEmpty {
            try begin(.moves)
            for move in moves {
                try Task.checkCancellation()
                try writer.append(MarkdownFormat.list.rawValue + F.date(move.at) + F.separator)
                try line(move.reason)
            }
        }
        if draft.includeNotes {
            guard let notes else { throw Problem(UI.stale) }
            try notes.validate()
            try begin(.notes)
            for field in WeekNotes.Field.allCases {
                let text = notes[keyPath: field.key]
                if text.clean.isEmpty { continue }
                try writer.append(field.rawValue + F.paragraph)
                try line(text)
            }
        }
        if draft.includeNext && !facts.upcoming.isEmpty {
            try begin(.next)
            try writer.append(UI.scheduled + F.paragraph)
            try tasks(facts.upcoming)
        }
        return try writer.finish(title: title)
    }
}
