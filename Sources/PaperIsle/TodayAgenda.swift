import Foundation

/// Navigation targets are scoped to the visible snapshot. A segment ID is
/// only unique within its task, and a calendar span carries no event data.
enum TodayAgenda {
    private enum Limit {
        static let single = 1
    }
    struct Block: Equatable, Sendable {
        let taskID: UUID
        let partID: UUID?
        let title: String
        let detail: String
        let interval: DateInterval
        var anchor: Anchor { .task(taskID, partID) }
    }

    /// Every list click is a new scroll request. A timeline click highlights
    /// the same list row without scrolling away from the selected segment.
    struct Focus: Equatable, Sendable {
        let id = UUID()
        let taskID: UUID
        let destination: Anchor?

        init(row: UUID) {
            taskID = row
            destination = nil
        }

        init(block: Block) {
            taskID = block.taskID
            destination = block.anchor
        }
    }

    enum Anchor: Hashable, Sendable {
        case task(UUID, UUID?), meeting(Date), opening(Date), now
    }

    enum Line: Identifiable, Sendable {
        case task(Block), meeting(DateInterval), opening(DateInterval), now(Date)

        var id: Anchor {
            switch self {
            case .task(let block): block.anchor
            case .meeting(let span): .meeting(span.start)
            case .opening(let span): .opening(span.start)
            case .now: .now
            }
        }

        var interval: DateInterval {
            switch self {
            case .task(let block): block.interval
            case .meeting(let span), .opening(let span): span
            case .now(let date): DateInterval(start: date, duration: .zero)
            }
        }

        /// Preserve the current/next segment when the same task occurs more
        /// than once. If all are past, locate the most recent one.
        static func destination(in lines: [Self], taskID: UUID, at now: Date) -> Block? {
            var last: Block?
            for case .task(let block) in lines where block.taskID == taskID {
                last = block
                if block.interval.end > now { break }
            }
            return last
        }

        static func target(in lines: [Self], taskID: UUID, at now: Date) -> Anchor? {
            destination(in: lines, taskID: taskID, at: now)?.anchor
        }
    }

    static func lines(blocks: [Block], meetings: [DateInterval], windows: [DateInterval], now: Date) -> [Line] {
        var lines = [Line.now(now)]
        lines.append(contentsOf: blocks.map(Line.task))
        lines.append(contentsOf: meetings.map(Line.meeting))
        lines.append(contentsOf: windows.map(Line.opening))
        return lines.sorted { $0.interval.start < $1.interval.start }
    }

    static func accepts(_ payload: [PlanDragPayload], session: UUID, version: UUID, visible: Set<UUID>,
                        opening: DateInterval, windows: [DateInterval], now: Date) -> Bool {
        guard payload.count == Limit.single, let source = payload.first, source.fromBacklog,
              source.sessionID == session, source.storeGeneration == version, source.partID == nil,
              visible.count <= PlanPolicy.maxItems, visible.contains(source.taskID),
              windows.count <= TodayOpenWindows.Scope.timeline.limit,
              opening.start.timeIntervalSinceReferenceDate.isFinite, opening.duration.isFinite,
              windows.contains(where: { $0.start == opening.start && $0.duration == opening.duration }),
              (try? PlanPolicy.validateDate(now)) != nil, (try? PlanPolicy.validateDate(opening.end)) != nil,
              opening.start >= now, let clock = PlanClock(date: opening.start), clock.exactDate(on: now) == opening.start,
              let day = PlanPolicy.calendar.dateInterval(of: .day, for: now), opening.end <= day.end,
              let minutes = Int(exactly: opening.duration / GanttSlotPlan.secondsPerMinute)
        else { return false }
        return PlanSchedulePart.minutesRange.contains(minutes)
    }
}
