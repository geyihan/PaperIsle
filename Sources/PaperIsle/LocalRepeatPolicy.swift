import Foundation
import IsleCore

/// A local occurrence owns both its task ID and its review identity. Only
/// current, single-day tasks can advance. Never clone an external receipt.
extension PlanItem {
    var closedLocalOccurrence: Bool { localRepeat != nil && !isUnfinished }
    // Cancelled tasks do not contribute to reports. Even a sub-minute
    // session must not disappear from totals through the skip shortcut.
    var hasOccurrenceWork: Bool { workLog != nil || (actualMinutes ?? .zero) != .zero }

    func validateLocalRepeat() throws {
        guard let rule = localRepeat else { return }
        try rule.validate()
        if rule.skipped && hasOccurrenceWork { throw LocalRepeatPolicy.workRecorded }
        guard origin == .local, planned != nil, localParentID == nil, scheduleParts == nil,
              (rule.occurrence == LocalRepeat.first) == (rule.seriesID == id),
              !rule.skipped || status == .cancelled else { throw LocalRepeatPolicy.invalid }
    }
}

enum LocalRepeatPolicy {
    static let invalid = Problem("本机重复任务须独立排期。请核对计划日、上级、子任务和分段。")
    static let closed = Problem("这一期已经结束。请在最新一期调整重复规则。")
    static let invalidSkip = Problem("请先保存排期或规则修改，再跳过本次。")
    static let workRecorded = Problem("本期已有工时，不能跳过。完成本期后会保留工时并创建下一期。")
    static let unavailable = Problem("下一期时间无效或超出计划范围，请调整时刻或停止重复。")
    static let skippedLabel = "已跳过"
    static let symbol = "repeat"
    static func label(_ rule: LocalRepeat) -> String { "本机重复 · 第 \(rule.occurrence) 期" }
    static let needsDate = "重复任务须保留计划日"
    static let cancelSeries = "取消并停止重复"
    private static let increment = 1

    private struct Identity: Hashable {
        let series: UUID
        let occurrence: Int
    }

    /// Gaps are legal after an explicit deletion. Neither a second open
    /// instance nor an open instance older than a closed one is legal.
    static func validateSeries(_ items: [PlanItem]) throws {
        var seen = Set<Identity>(), latest = [UUID: Int](), terminal = [UUID: Int]()
        var parents = Set<UUID>(), members = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            if let parent = item.localParentID { parents.insert(parent) }
            guard let rule = item.localRepeat else { continue }
            members.insert(item.id)
            let key = Identity(series: rule.seriesID, occurrence: rule.occurrence)
            guard seen.insert(key).inserted else { throw invalid }
            latest[key.series] = max(latest[key.series] ?? .zero, key.occurrence)
            // A plain cancellation stops the series. Only an explicit skip
            // or completion may be followed by another occurrence.
            if item.isUnfinished || (item.status == .cancelled && !rule.skipped) {
                guard terminal.updateValue(key.occurrence, forKey: key.series) == nil else { throw invalid }
            }
        }
        guard parents.isDisjoint(with: members), terminal.allSatisfy({ latest[$0.key] == $0.value }) else {
            throw invalid
        }
        for item in items where latest[item.id] != nil {
            guard item.localRepeat?.seriesID == item.id else { throw invalid }
        }
    }

    /// Called before the existing archive transaction. Only a transition
    /// from an open task can create an occurrence, never a reload or replay.
    static func successor(before: PlanItem?, after: PlanItem) throws -> PlanItem? {
        guard before?.localRepeat != nil || after.localRepeat != nil else { return nil }
        if let before, before.closedLocalOccurrence {
            guard before.status == after.status, before.localRepeat == after.localRepeat,
                  before.completed == after.completed, before.planned == after.planned,
                  before.plannedClock == after.plannedClock else { throw closed }
            return nil
        }
        guard let rule = after.localRepeat else { return nil }
        try after.validateLocalRepeat()
        if let old = before?.localRepeat {
            guard old.seriesID == rule.seriesID, old.occurrence == rule.occurrence else { throw invalid }
        } else {
            guard rule.occurrence == LocalRepeat.first, before?.isUnfinished ?? after.isUnfinished else {
                throw invalid
            }
        }
        if rule.skipped {
            guard before?.hasOccurrenceWork != true else { throw workRecorded }
            guard let before, var expected = before.localRepeat, before.planned == after.planned,
                  before.plannedClock == after.plannedClock else {
                throw invalidSkip
            }
            expected.skipped = true
            guard expected == rule else { throw invalidSkip }
        }
        guard after.status == .done || rule.skipped else { return nil }
        guard let before, before.isUnfinished, let planned = after.planned,
              rule.occurrence < Int.max else { throw invalid }
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(after.due)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = .current
        let day = try rule.nextDay(planned: planned, completed: after.completed, calendar: calendar)
        if let clock = after.plannedClock, clock.exactDate(on: day, in: calendar.timeZone) == nil {
            throw unavailable
        }
        let due = try after.due.map { try shiftedDeadline($0, from: planned, to: day, in: calendar) }
        // Copy only reusable planning inputs. Progress, actual work, moves,
        // pins, dependencies and completion belong to the old occurrence.
        let newRule = LocalRepeat(seriesID: rule.seriesID, occurrence: rule.occurrence + increment,
                                  frequency: rule.frequency, interval: rule.interval, anchorDay: rule.anchorDay)
        let next = PlanItem(title: after.title, planned: day, original: day, due: due, key: after.key,
                            libraryName: after.libraryName, project: after.project, tags: after.tags,
                            anchor: after.anchor, note: after.note, plannedClock: after.plannedClock,
                            estimatedMinutes: after.estimatedMinutes, durationDays: after.durationDays,
                            milestone: after.milestone, materials: after.materials, localRepeat: newRule)
        try next.validate()
        return next
    }

    private static func shiftedDeadline(_ due: Date, from planned: Date, to day: Date,
                                        in calendar: Calendar) throws -> Date {
        let clock: Set<Calendar.Component> = [.hour, .minute, .second]
        guard let distance = calendar.dateComponents([.day], from: calendar.startOfDay(for: planned), to: day).day,
              let shifted = calendar.date(byAdding: .day, value: distance, to: due),
              calendar.dateComponents(clock, from: due) == calendar.dateComponents(clock, from: shifted),
              let time = PlanClock(date: shifted, in: calendar.timeZone),
              time.exactDate(on: shifted, in: calendar.timeZone) != nil else { throw unavailable }
        try PlanPolicy.validateDate(shifted)
        return shifted
    }
}
