import SwiftUI
import AppKit

enum GridPartLabel {
    static let lock = "lock.fill"
    static let pinned = "已固定"
    static let pin = "固定排期"
    static let unpin = "取消固定"
    static let smart = "智能改期"
    static let smartPart = "仅改期这一段…"
    static let resize = "拖动调整这一段的时长，任务估时不变"
    static let overlap = "与当前列的其他任务重叠"
    static let gripHeight: CGFloat = 8
    static let gripWidth: CGFloat = 28
    static let gripLine: CGFloat = 3
    static let gripTint = 0.45
    static let gripDistance: CGFloat = 2
    static let minimumHeight: CGFloat = 12
    static let handleRatio: CGFloat = 0.4
    static func warning(_ minutes: Int) -> String { "重叠 \(minutes) 分钟" }
}

extension DayTimelineBlock {
    var pinnedOnGrid: Bool {
        if item.schedulePinned == true { return true }
        guard let id = part?.id else { return false }
        return item.scheduleParts?.first { $0.id == id }?.schedulePinned == true
    }

    func proposal(day: Date, version: UUID, start: PlanClock? = nil, duration: Int? = nil) -> DayTimelineTimeProposal {
        DayTimelineTimeProposal(item: item, targetDay: day, targetClock: start ?? startClock,
            targetEstimatedMinutes: part == nil ? duration : nil,
            version: version, partID: part?.id, partMinutes: part == nil ? nil : duration)
    }

    /// Clip only an explicit resize, never a move. Keep durations smaller than the
    /// usual quarter hour and preserve any odd minutes when stepping the handle.
    func resizeMinutes(delta: CGFloat, hourHeight: CGFloat) -> Int {
        guard let part else {
            return DayTimelineLayout.snappedDuration(deltaY: delta, initialMinutes: durationMinutes,
                                                     startMinute: startMinute, hourHeight: hourHeight)
        }
        let day = PlanClock.minutesPerDay
        guard delta.isFinite, hourHeight.isFinite, hourHeight > .zero,
              PlanSchedulePart.minutesRange.contains(durationMinutes), (.zero..<day).contains(startMinute),
              let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount,
              let index = parts.firstIndex(where: { $0.id == part.id }) else { return durationMinutes }
        let step = DayTimelineLayout.snapMinutes
        let rawMinutes = delta / hourHeight * CGFloat(PlanClock.minutesPerHour)
        let bounded = min(CGFloat(day), max(-CGFloat(day), rawMinutes))
        let difference = Int((bounded / CGFloat(step)).rounded()) * step
        var available = day - startMinute
        if let next = parts.dropFirst(index + 1).first, next.day == parts[index].day,
           (try? next.clock.validate()) != nil {
            available = min(available, next.clock.totalMinutes - startMinute)
        }
        if let remaining = item.remainingPartMinutes { available = min(available, durationMinutes + remaining) }
        return max(PlanSchedulePart.minutesRange.lowerBound, min(available, durationMinutes + difference))
    }
}

extension DayTimelineSnapshot {
    /// Drag feedback is limited to visible blocks. The final preflight uses the
    /// full revision and calendar. Merge overlap minutes so stacked tasks and a
    /// meeting in the same slot do not inflate the displayed duration.
    func overlapMinutes(excluding source: DayTimelineBlock.GridID, start: Int, minutes: Int,
                        calendarVisible: Bool, settings: PlanCapacitySettings) -> Int {
        guard (.zero..<PlanClock.minutesPerDay).contains(start), minutes > .zero else { return .zero }
        let end = start + min(minutes, PlanClock.minutesPerDay - start)
        var spans: [Range<Int>] = []
        func add(_ from: Int, _ to: Int) {
            let lower = max(start, from), upper = min(end, to)
            if lower < upper { spans.append(lower..<upper) }
        }
        for block in timedBlocks where block.gridID != source && block.item.isUnfinished &&
            !GanttScheduleSpan.isMilestone(block.item, settings: settings) {
            add(block.startMinute, block.endMinute)
        }
        if calendarVisible {
            for meeting in meetingBlocks where !meeting.displayOnly {
                add(meeting.startMinute, meeting.endMinute)
            }
        }
        var total = Int.zero, cursor = start
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            total += max(.zero, span.upperBound - max(cursor, span.lowerBound))
            cursor = max(cursor, span.upperBound)
        }
        return total
    }
}

struct GridPartMenu: View {
    let block: DayTimelineBlock
    let day: Date
    let version: UUID
    let togglePin: ((PlanItem, UUID?, UUID) -> Void)?
    let suggest: ((DayTimelineTimeProposal) -> Void)?

    var body: some View {
        if let togglePin {
            Button(block.pinnedOnGrid ? GridPartLabel.unpin : GridPartLabel.pin) {
                togglePin(block.item, block.part?.id, version)
            }
        }
        if let suggest, !block.pinnedOnGrid {
            Button(block.part == nil ? GridPartLabel.smart : GridPartLabel.smartPart) {
                suggest(block.proposal(day: day, version: version))
            }
        }
    }
}

/// A separate hit target prevents a resize from starting a week drag. Do not
/// draw a handle taller than the reservation or cover the neighboring row.
struct GridPartResizeHandle: View {
    let block: DayTimelineBlock
    let width: CGFloat
    let hourHeight: CGFloat
    let preview: (Int) -> Void
    let commit: (Int) -> Void
    private typealias UI = GridPartLabel

    var body: some View {
        let height = DayTimelineLayout.blockHeight(for: block, hourHeight: hourHeight)
        Rectangle()
            .fill(Color.clear)
            .frame(width: width, height: min(UI.gripHeight, height * UI.handleRatio))
            .overlay {
                Capsule().fill(Ink.secondary.opacity(UI.gripTint))
                    .frame(width: min(width, UI.gripWidth), height: UI.gripLine)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: UI.gripDistance, coordinateSpace: .global)
                    .onChanged { value in
                        preview(block.resizeMinutes(delta: value.translation.height, hourHeight: hourHeight))
                    }
                    .onEnded { value in
                        commit(block.resizeMinutes(delta: value.translation.height, hourHeight: hourHeight))
                    }
            )
            .help(GridPartLabel.resize)
    }
}
