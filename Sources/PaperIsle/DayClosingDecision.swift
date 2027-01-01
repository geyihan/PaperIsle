import Foundation

/// One row per execution. This is the gap shown in the UI, not the duration
/// passed to RemainingReservation, which expects all still-needed minutes.
enum DayClosingDecision: Equatable, Sendable {
    case reserve(Int), shortExternal(Int), manual, covered, active, review, pinned, external, otherZone, wholeOccurrence

    private enum Copy {
        static let manual = "未估时，勾选后填写仍需分钟数"
        static let covered = "已有后续安排，保留原时段"
        static let review = "需核对估时与原排期，暂不自动顺延"
        static let external = "请单独核对 OmniFocus 估时与已用时间，保留原排期"
        static let wholeOccurrence = "本机重复任务只能整项连续排期，请在任务详情中调整本次安排。"
        static func gap(_ minutes: Int) -> String { "仅补缺口 " + PlanTimeModel.formatMinutes(minutes) }
        static func shortExternal(_ minutes: Int) -> String {
            "OmniFocus 估时 " + PlanTimeModel.formatMinutes(minutes)
                + "，最少预留 " + PlanTimeModel.formatMinutes(DayTimelineLayout.minBlockMinutes)
        }
    }

    var label: String {
        switch self {
        case .reserve(let minutes): Copy.gap(minutes)
        case .shortExternal(let minutes): Copy.shortExternal(minutes)
        case .manual: Copy.manual
        case .covered: Copy.covered
        case .active: SmartBatchInput.Note.started
        case .review: Copy.review
        case .pinned: SmartBatchInput.Note.fixed
        case .external: Copy.external
        case .otherZone: SmartBatchInput.Note.otherZone
        case .wholeOccurrence: Copy.wholeOccurrence
        }
    }

    var selected: Bool {
        switch self {
        case .reserve, .shortExternal: true
        default: false
        }
    }

    var exclusion: String? {
        selected || self == .manual ? nil : label
    }

    init(item: PlanItem, now: Date, settings: PlanCapacitySettings, catalog: OmniCatalog?) {
        do {
            try settings.validate()
            try PlanPolicy.validateDate(now)
            try item.validate()
            guard item.isUnfinished, !item.missing,
                  (item.durationDays ?? PlanCapacitySettings.durationDaysRange.lowerBound)
                      == PlanCapacitySettings.durationDaysRange.lowerBound,
                  !GanttScheduleSpan.isMilestone(item, settings: settings)
            else { self = .review; return }
            guard item.schedulePinned != true else { self = .pinned; return }
            if let parts = item.scheduleParts {
                guard parts.allSatisfy({ $0.uses(.current) }) else { self = .otherZone; return }
                let work = try PlanRemainder(item: item, now: now)
                guard !work.active else { self = .active; return }
                if work.futureMinutes > .zero, work.gapMinutes == .zero { self = .covered; return }
                guard WeekBacklogModel.canAppend(item, remainder: work) else { self = .review; return }
                guard let gap = work.gapMinutes else { self = .manual; return }
                // Missed reservations still consume the original booking budget.
                // Never convert them into effort or silently release a past part.
                guard let available = item.remainingPartMinutes, gap <= available else { self = .review; return }
                self = .reserve(gap)
                return
            }

            if let slot = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings) {
                if now < slot.start { self = .covered; return }
                if now < slot.end { self = .active; return }
            } else if let day = item.planned, PlanPolicy.calendar.compare(day, to: now, toGranularity: .day) == .orderedDescending {
                self = .covered
                return
            }
            if item.origin == .omniFocus {
                // External tasks are whole-task moves only, with no duration override.
                guard item.actualSeconds == .zero,
                      let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
                      PlanCapacitySettings.estimatedRange.contains(minutes)
                else { self = .external; return }
                self = minutes < DayTimelineLayout.minBlockMinutes ? .shortExternal(minutes) : .reserve(minutes)
                return
            }
            let work = try PlanRemainder(item: item, now: now)
            // Evening promises to book only the gap. A whole-task move would
            // overbook partial work, short estimates, or an unknown duration.
            if item.localRepeat != nil, work.remainingMinutes != .zero {
                guard item.actualSeconds == .zero, let minutes = item.estimatedMinutes,
                      minutes >= DayTimelineLayout.minBlockMinutes else { self = .wholeOccurrence; return }
            }
            guard let amount = work.remainingMinutes else { self = .manual; return }
            self = amount > .zero ? .reserve(amount) : .review
        } catch {
            self = .review
        }
    }
}
