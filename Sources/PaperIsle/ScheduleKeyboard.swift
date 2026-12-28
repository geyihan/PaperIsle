import SwiftUI

/// Pointer, keyboard and VoiceOver all submit the same version-checked proposals.
enum TimelineStep: String, CaseIterable {
    case earlier = "提前 15 分钟", later = "推迟 15 分钟"
    case shorter = "缩短 15 分钟", longer = "延长 15 分钟"
    case previous = "移至前一天", next = "移至后一天"

    static func action(key: KeyEquivalent, modifiers: EventModifiers) -> Self? {
        if modifiers == .option {
            switch key {
            case .upArrow: return .earlier
            case .downArrow: return .later
            case .leftArrow: return .previous
            case .rightArrow: return .next
            default: break
            }
        }
        if modifiers == [.option, .shift] {
            if key == .upArrow { return .shorter }
            if key == .downArrow { return .longer }
        }
        return nil
    }

    func proposal(for block: DayTimelineBlock, day: Date, version: UUID) -> DayTimelineTimeProposal? {
        guard block.item.scheduleParts == nil else { return nil }
        let step = DayTimelineLayout.snapMinutes
        var minute = block.startMinute
        var date = day
        var duration: Int?
        switch self {
        case .earlier: minute -= step
        case .later: minute += step
        case .shorter, .longer:
            let target = block.durationMinutes + (self == .shorter ? -step : step)
            guard target >= DayTimelineLayout.minBlockMinutes,
                  PlanCapacitySettings.estimatedRange.contains(target) else { return nil }
            duration = target
        case .previous, .next:
            guard let target = PlanPolicy.calendar.date(byAdding: .day, value: self == .previous ? -1 : 1, to: day)
            else { return nil }
            date = target
        }
        guard minute >= .zero, minute + (duration ?? block.durationMinutes) <= PlanClock.minutesPerDay else { return nil }
        let clock = PlanClock(hour: minute / PlanClock.minutesPerHour, minute: minute % PlanClock.minutesPerHour)
        guard clock.exactDate(on: date) != nil else { return nil }
        return DayTimelineTimeProposal(item: block.item, targetDay: date, targetClock: clock,
                                       targetEstimatedMinutes: duration, version: version)
    }
}

struct TimelineBlockControls: ViewModifier {
    let block: DayTimelineBlock
    let stateLabel: String
    let day: Date
    let version: UUID
    let editable: Bool
    let edit: (PlanItem) -> Void
    let commit: (DayTimelineTimeProposal) -> Void

    func body(content: Content) -> some View {
        let summary = [day.formatted(Desktop.dateFormat), block.part?.label, block.timeRangeLabel, stateLabel]
            .compactMap { $0 }.joined(separator: PlanCalendarLayout.separator)
        return content.focusable()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: block.item.title))
            .accessibilityValue(Text(verbatim: summary))
            .accessibilityHint(editable ? "回车查看详情，按住 Option 和方向键改期，加 Shift 和上下键调整时长" : "回车查看详情")
            .accessibilityAction { edit(block.item) }
            .accessibilityActions {
                if editable {
                    ForEach(TimelineStep.allCases, id: \.self) { action in
                        if let target = action.proposal(for: block, day: day, version: version) {
                            Button(action.rawValue) { commit(target) }
                        }
                    }
                }
            }
            .onKeyPress(keys: [.return, .upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { key in
                if key.key == .return && key.modifiers.isEmpty { edit(block.item); return .handled }
                guard editable, let action = TimelineStep.action(key: key.key, modifiers: key.modifiers),
                      let target = action.proposal(for: block, day: day, version: version) else { return .ignored }
                commit(target)
                return .handled
            }
    }
}

enum GanttStep: String, CaseIterable {
    case earlier = "整体提前一天", later = "整体推迟一天"
    case startEarlier = "起点提前一天", startLater = "起点推迟一天"
    case endEarlier = "缩短一天", endLater = "延长一天"
    case dueEarlier = "截止提前一天", dueLater = "截止推迟一天"

    static func action(key: KeyEquivalent, modifiers: EventModifiers) -> Self? {
        let earlier = key == .leftArrow || key == .upArrow
        let horizontal = key == .leftArrow || key == .rightArrow
        guard horizontal || key == .upArrow || key == .downArrow else { return nil }
        if modifiers == .option {
            if horizontal { return earlier ? .earlier : .later }
            return earlier ? .dueEarlier : .dueLater
        }
        if modifiers == [.option, .shift] {
            if horizontal { return earlier ? .startEarlier : .startLater }
            return earlier ? .endEarlier : .endLater
        }
        return nil
    }

    func target(_ row: GanttProjection.Row) -> GanttFourWayTarget? {
        guard let span = row.scheduleSpan, !span.conflict else { return nil }
        let kind: GanttDragKind
        let base: Date
        switch self {
        case .earlier, .later: kind = .shiftBody; base = span.startDay
        case .startEarlier, .startLater: kind = .resizeLeft; base = span.startDay
        case .endEarlier, .endLater: kind = .resizeRight; base = span.estimatedEnd
        case .dueEarlier, .dueLater:
            guard let due = span.dueDay else { return nil }
            kind = .moveDue
            base = due
        }
        guard kind == .moveDue ? row.canMoveDue : row.canMove,
              !span.isMilestone || kind == .shiftBody || kind == .moveDue else { return nil }
        let backwards = self == .earlier || self == .startEarlier || self == .endEarlier || self == .dueEarlier
        let delta = backwards ? -1 : 1
        if kind == .resizeLeft || kind == .resizeRight {
            let newDuration = span.durationDays + (kind == .resizeLeft ? -delta : delta)
            guard PlanCapacitySettings.durationDaysRange.contains(newDuration) else { return nil }
        }
        guard let day = PlanPolicy.calendar.date(byAdding: .day, value: delta, to: base),
              (try? PlanPolicy.validateDate(day)) != nil else { return nil }
        return GanttFourWayHitMap.computeTarget(kind: kind, span: span, draggedTo: day)
    }
}

struct GanttKeyControls: ViewModifier {
    let row: GanttProjection.Row
    let move: ((PlanItem, GanttFourWayTarget) -> Void)?
    let dependencies: ((PlanItem) -> Void)?

    func body(content: Content) -> some View {
        content.accessibilityActions {
            if let dependencies, row.item.status.countsAsWork {
                Button("管理前置依赖") { dependencies(row.item) }
            }
            if let move {
                ForEach(GanttStep.allCases, id: \.self) { action in
                    if let target = action.target(row) {
                        Button(action.rawValue) { move(row.item, target) }
                    }
                }
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: .down) { key in
            guard let move, let action = GanttStep.action(key: key.key, modifiers: key.modifiers),
                  let target = action.target(row) else { return .ignored }
            move(row.item, target)
            return .handled
        }
    }
}
