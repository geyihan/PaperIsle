import Foundation

extension WeekVariance {
    struct Finding: Identifiable, Sendable {
        enum Kind: String, Sendable { case timing, moved, missing, outside, balanced, estimate }
        let id: Kind
        let title: String
        let evidence: String
        let task: UUID?
    }

    enum Copy {
        static let maximumFindings = 3, repeatedChanges = 2
        static let unknown = "未记录", noEstimate = "未估时", notApplicable = "—"
        static let none = "暂无可比时长", current = "当前排期", original = "原计划"
        static let confirmed = "确认计划"
        static let notCaptured = "没有这周的原计划，按当前排期计算。"
        static let effortNote = "按实际发生时间归周，含未完成任务。未记录的用时不按零计算。"
        static let estimateNote = "只比较本周完成的独立任务，使用整项累计实耗，可能包含其他周及未归日的旧记录。"
        static let noEvidence = "可比数据不足，暂不推算下次用时。"
        static let buffer = "核对临时任务明细，下周可为经常出现的事项留出时间。"
        static let edits = "先确认剩余步骤，再决定是否分段。原排时长不能直接当作剩余用时。"
        static let smaller = "记录时长较短可能源于漏记，先核对明细再调整估时。"
        static let larger = "核对实际投入与原估时，下次安排同类任务时预留缓冲。"
        static let noCompleted = "暂无已完成的独立任务"
        static let noDuration = "尚无实际用时。请先核对已有记录，只补录确实遗漏的时段。"
        static let noOriginalEstimate = "首次留存时没有估时。实际用时已记录，后补估时不回算本次偏差。"
        static let noCurrentEstimate = "实际用时已记录。缺少估时，暂时无法比较。"
        static func missingNote(_ row: Row) -> String {
            guard row.cumulative > .zero else { return noDuration }
            return row.estimatedAtCapture ? noOriginalEstimate : noCurrentEstimate
        }
        static func planResult(_ finished: Int, _ planned: Int) -> String {
            planned > .zero ? "\(finished)/\(planned) 项" : notApplicable
        }
        static let even = "有记录的任务中，累计用时与估时一致。"
        static let separator = " · "
        static func duration(_ seconds: Int) -> String { PlanWorkFormat.duration(seconds) }
        static func effort(_ seconds: Int) -> String { seconds > .zero ? duration(seconds) : unknown }
        static func time(_ minutes: Int?) -> String { minutes.map(PlanTimeModel.formatMinutes) ?? noEstimate }
        static func baseline(_ date: Date, zone: String?, confirmed: Bool = false) -> String {
            let value = date.formatted(.dateTime.month().day().hour().minute())
            let local = zone == TimeZone.current.identifier ? "" : "（本机时间）"
            return (confirmed ? "已确认 " : "首次留存 ") + value + local
        }
        static func status(_ row: Row) -> String {
            switch row.outcome {
            case .finished: "已完成"
            case .open: "未完成"
            case .otherWeek: "其他周完成"
            case .unknown: "完成日未知"
            case .adjusted: "已调整"
            case .moved: "移出本周"
            case .extra: row.completed ? "临时完成" : "临时任务"
            case .added: row.completed ? "计划外完成" : "原计划未收录"
            case .outside: row.completed ? "跨周完成" : "跨周投入"
            case .unplanned: row.completed ? "未排期完成" : "未排期"
            }
        }
    }

    var basis: String { isConfirmed ? Copy.confirmed : (hasBaseline ? Copy.original : Copy.current) }
    var stamp: String {
        guard let capturedAt else { return Copy.notCaptured }
        return Copy.baseline(capturedAt, zone: zone, confirmed: isConfirmed)
    }
    var knownMinutes: String {
        if minutes > .zero { return PlanTimeModel.formatMinutes(minutes) }
        return missing > .zero ? Copy.noEstimate : Copy.notApplicable
    }
    var coverageText: String {
        guard !estimates.isEmpty else { return Copy.noCompleted }
        return "可比 \(comparable)/\(estimates.count) 项 · 缺记录 \(estimates.count - comparable) 项"
    }
    var differenceText: String {
        guard comparable > .zero else { return Copy.none }
        return "超出 \(Copy.duration(overSeconds)) · 少用 \(Copy.duration(underSeconds))"
    }
    var changeText: String {
        let completed = rows.lazy.filter(\.completed).count
        var parts = ["实际完成 \(completed) 项"]
        if added > .zero { parts.append("原计划未收录 \(added) 项") }
        if removed > .zero { parts.append("移出 \(removed) 项") }
        if adjusted > .zero { parts.append("调整 \(adjusted) 项") }
        if cancelled > .zero { parts.append("取消 \(cancelled) 项") }
        if missing > .zero { parts.append("\(missing) 项未估时") }
        return parts.joined(separator: Copy.separator)
    }
    var outsideText: String {
        let basis = hasBaseline ? "原计划外" : "本周排期外"
        return "\(basis)已记录 \(Copy.duration(outside))"
    }

    var gapText: String? {
        guard let last = trend.last, last.closed, hasBaseline else { return nil }
        if last.unlogged > .zero { return "原计划有 \(last.unlogged) 项未记录投入，暂不计算差额。" }
        guard let delta = last.delta else { return nil }
        return "记录投入与原排时长相差 \(WeekReflection.Copy.delta(seconds: delta))，含计划外投入。"
    }

    var findings: [Finding] {
        var result = [Finding]()
        if let forecast, let minutes = forecast.value.suggestedMinutes,
           let row = estimates.first(where: { $0.id == forecast.id }) {
            let stats = forecast.value
            result.append(.init(id: .estimate,
                title: "同类任务近 \(stats.sampleCount) 次有 \(stats.overCount) 次超出估时",
                evidence: "「\(row.title)」同组记录的中位数为 \(Copy.time(minutes))。下次安排可按此时长预览。",
                task: row.id))
        }
        let pending = rows.filter { $0.original != nil && !$0.completed && $0.outcome != .otherWeek && $0.outcome != .unknown }
        let repeated = pending.filter { $0.changes >= Copy.repeatedChanges }.max { $0.changes < $1.changes }
        if let row = repeated ?? pending.first(where: { $0.outcome == .moved }) ?? pending.first {
            let title = repeated == nil ? "\(basis)仍有 \(pending.count) 项未完成" : "本周有任务改期 \(row.changes) 次"
            result.append(.init(id: .moved, title: title, evidence: "「\(row.title)」\(Copy.status(row))。\(Copy.edits)", task: row.id))
        }
        if forecast == nil, let lead = estimates.first(where: { ($0.delta ?? .zero) != .zero }), let delta = lead.delta {
            let hint = delta > .zero ? Copy.larger : Copy.smaller
            result.append(.init(id: .timing, title: "偏差最大的一项 \(WeekReflection.Copy.delta(seconds: delta))",
                                evidence: "「\(lead.title)」\(Copy.time(lead.estimate)) → \(Copy.duration(lead.cumulative))。\(hint)",
                                task: lead.id))
        }
        if let row = estimates.first(where: { $0.delta == nil }) {
            result.append(.init(id: .missing, title: "\(estimates.count - comparable) 项已完成任务缺估时或实耗",
                                evidence: Copy.missingNote(row), task: row.id))
        }
        if outside > .zero {
            result.append(.init(id: .outside, title: outsideText, evidence: Copy.buffer,
                                task: rows.first(where: { $0.original == nil && $0.seconds > .zero })?.id))
        }
        if result.isEmpty && !empty {
            result.append(.init(id: .balanced, title: comparable > .zero ? Copy.even : Copy.noEvidence,
                                evidence: Copy.effortNote, task: nil))
        }
        return Array(result.prefix(Copy.maximumFindings))
    }

    /// Explicit allowlist. Recommendations can contain task names and should
    /// never be joined into the default clipboard payload.
    var summary: String {
        let lines = [stamp, "\(basis)完成 \(Copy.planResult(finished, planned)) · 已知安排 \(knownMinutes)",
                     "该周实际投入 \(Copy.effort(seconds))", changeText, outside > .zero ? outsideText : "",
                     gapText ?? "", coverageText, differenceText, Copy.effortNote, Copy.estimateNote]
            + findings.filter { $0.id != .outside }.map(\.title)
        return lines.filter { !$0.isEmpty }.joined(separator: WeekReflection.Copy.lineBreak)
    }
}
