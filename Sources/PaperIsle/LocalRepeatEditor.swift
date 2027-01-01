import Foundation
import SwiftUI
import IsleCore

// Draft changes only. The store checks the original occurrence again at commit.
enum LocalRepeatEditing {
    static func available(_ item: PlanItem, original: PlanItem?, hasFamily: Bool) -> Bool {
        guard item.origin == .local, item.planned != nil, item.localParentID == nil,
              item.scheduleParts == nil, !hasFamily else { return false }
        if let original {
            guard original.id == item.id, original.origin == .local,
                  original.isUnfinished || original.localRepeat != nil else { return false }
        }
        return item.isUnfinished || item.localRepeat != nil
    }

    static func choose(_ frequency: LocalRepeat.Frequency?, in item: inout PlanItem, original: PlanItem?) {
        guard available(item, original: original, hasFamily: false), item.isUnfinished,
              original?.closedLocalOccurrence != true, let day = item.planned else { return }
        guard let frequency else { item.localRepeat = nil; return }
        let previous = item.localRepeat ?? original?.localRepeat
        if let previous, frequency == previous.frequency {
            item.localRepeat = previous
            return
        }
        let anchor = frequency == .monthly ? PlanPolicy.calendar.component(.day, from: day) : nil
        item.localRepeat = LocalRepeat(seriesID: previous?.seriesID ?? item.id,
                                       occurrence: previous?.occurrence ?? LocalRepeat.first,
                                       frequency: frequency, anchorDay: anchor)
    }

    static func canSkip(_ item: PlanItem, original: PlanItem?) -> Bool {
        guard let original, original.isUnfinished, original.localRepeat != nil,
              !original.hasOccurrenceWork, !item.hasOccurrenceWork,
              available(item, original: original, hasFamily: false) else { return false }
        return item.isUnfinished && item.localRepeat == original.localRepeat &&
            item.planned == original.planned && item.plannedClock == original.plannedClock
    }

    static func toggleSkip(_ item: inout PlanItem, original: PlanItem?) {
        guard let original, original.id == item.id, original.isUnfinished,
              var rule = original.localRepeat else { return }
        if canSkip(item, original: original) {
            rule.skipped = true
            item.localRepeat = rule
            item.status = .cancelled
            item.completed = nil
        } else if item.status == .cancelled, item.localRepeat?.skipped == true {
            rule.skipped = true
            guard rule == item.localRepeat else { return }
            item.localRepeat = original.localRepeat
            item.status = original.status
        }
    }
}

struct LocalRepeatEditor: View {
    private typealias Edit = LocalRepeatEditing
    private typealias Frequency = LocalRepeat.Frequency
    private enum UI {
        static let title = "本机重复", off = "不重复", skip = "跳过本次", undo = "撤销跳过"
        static let skipped = "保存后跳过本次，并创建下一期。"
        static let stopped = "保存后停止重复，保留历史记录。"
        static let cancelled = "取消本次会停止重复。如需保留下期，请先恢复状态，再选「跳过本次」。"
        static let applies = "修改适用于本次和后续任务。截止时间随计划日平移，每期单独记录工时。"
        static let upgrade = "首次启用会备份已有计划。旧版纸屿无法读取含重复任务的存档。"
        static let next = "下一期", ifToday = "若今天完成，下一期"
        static let historical = "历史期"
        static let monthHint = "当月没有该日期时取月末，之后恢复原日号。"
        static func name(_ frequency: Frequency) -> String {
            switch frequency {
            case .daily: "按天"
            case .weekly: "按周"
            case .monthly: "按月"
            case .weekdays: "工作日（周一至周五）"
            case .afterCompletion: "完成后"
            }
        }
        static func spacing(_ repeatRule: LocalRepeat) -> String {
            let n = repeatRule.interval
            switch repeatRule.frequency {
            case .daily: return "每 \(n) 天"
            case .weekly: return "每 \(n) 周"
            case .monthly: return "每 \(n) 个月"
            case .weekdays: return name(.weekdays)
            case .afterCompletion: return "完成 \(n) 天后"
            }
        }
        static func monthly(_ day: Int) -> String { "每月 \(day) 日" }
        static func summary(_ rule: LocalRepeat) -> String {
            let anchor = rule.anchorDay.map { " · " + monthly($0) } ?? ""
            return "第 \(rule.occurrence) 期 · " + spacing(rule) + anchor
        }
        static func preview(_ day: Date, conditional: Bool) -> String {
            (conditional ? ifToday : next) + " " + day.formatted(Desktop.dateFormat)
        }
    }

    @Binding var item: PlanItem
    let original: PlanItem?
    let hasFamily: Bool

    var body: some View {
        if Edit.available(item, original: original, hasFamily: hasFamily) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if let rule = original?.localRepeat, original?.closedLocalOccurrence == true {
                    Label(rule.skipped ? LocalRepeatPolicy.skippedLabel : UI.historical,
                          systemImage: LocalRepeatPolicy.symbol)
                    hint(UI.summary(rule))
                } else if let rule = item.localRepeat, rule.skipped {
                    Button(UI.undo) { Edit.toggleSkip(&item, original: original) }
                    hint(UI.skipped)
                    preview(rule)
                } else if let rule = item.localRepeat, !item.isUnfinished {
                    hint(UI.summary(rule))
                    if item.status == .done { preview(rule) }
                    else { hint(UI.cancelled) }
                } else {
                    options
                }
                if item.localRepeat != nil && original?.localRepeat == nil { hint(UI.upgrade) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlSize(.small)
        }
    }

    @ViewBuilder private var options: some View {
        Picker(UI.title, selection: Binding(
            get: { item.localRepeat?.frequency },
            set: { frequency in
                guard !hasFamily else { return }
                Edit.choose(frequency, in: &item, original: original)
            }
        )) {
            Text(UI.off).tag(Frequency?.none)
            ForEach(Frequency.allCases, id: \.self) { frequency in
                Text(UI.name(frequency)).tag(Optional(frequency))
            }
        }.pickerStyle(.menu)
        if let rule = item.localRepeat {
            if rule.frequency != .weekdays {
                Stepper(value: Binding(get: { rule.interval }, set: { value in
                    guard LocalRepeat.intervalRange.contains(value), item.localRepeat == rule,
                          item.isUnfinished else { return }
                    item.localRepeat?.interval = value
                }), in: LocalRepeat.intervalRange) {
                    Text(UI.spacing(rule)).monospacedDigit()
                }
            }
            if let anchor = rule.anchorDay {
                Stepper(value: Binding(get: { anchor }, set: { value in
                    guard LocalRepeat.anchorDayRange.contains(value), item.localRepeat == rule,
                          item.isUnfinished else { return }
                    item.localRepeat?.anchorDay = value
                }), in: LocalRepeat.anchorDayRange) {
                    Text(UI.monthly(anchor)).monospacedDigit()
                }
                hint(UI.monthHint)
            }
            preview(rule)
            if original?.localRepeat != nil {
                if item.hasOccurrenceWork || original?.hasOccurrenceWork == true {
                    hint(LocalRepeatPolicy.workRecorded.message)
                } else {
                    Button(UI.skip) { Edit.toggleSkip(&item, original: original) }
                        .disabled(!Edit.canSkip(item, original: original))
                        .help(Edit.canSkip(item, original: original) ? UI.skipped : LocalRepeatPolicy.invalidSkip.message)
                }
            }
            hint(UI.applies)
        } else if original?.localRepeat != nil {
            hint(UI.stopped)
        }
    }

    @ViewBuilder private func preview(_ rule: LocalRepeat) -> some View {
        if let date = item.planned,
           let next = try? rule.nextDay(planned: date, completed: item.completed ?? .now),
           item.plannedClock == nil || item.plannedClock?.exactDate(on: next) != nil {
            let conditional = rule.frequency == .afterCompletion && !rule.skipped && item.completed == nil
            Text(UI.preview(next, conditional: conditional))
                .font(.callout).foregroundStyle(Ink.accent)
        } else {
            hint(LocalRepeatPolicy.unavailable.message)
        }
    }

    private func hint(_ value: String) -> some View {
        Text(value).font(.caption).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
