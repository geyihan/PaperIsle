import Foundation

/// Resolves the board period that reveals a task for explicit drill-through.
/// Callers remain responsible for scope and permission checks.
enum PlannerCardLocator {
    static func period(
        for card: TaskBoardScope.Card,
        preferred: TaskBoardPeriod,
        now: Date
    ) -> TaskBoardPeriod? {
        let item = card.item
        let parts = item.scheduleParts ?? []
        guard (try? PlanPolicy.validateDate(now)) != nil,
              (try? preferred.validate()) != nil,
              item.status.countsAsWork,
              !item.missing, !card.isHistorical, !card.closedProject,
              (try? PlanPolicy.validateDate(card.deadline)) != nil,
              parts.count <= PlanSchedulePart.maximumCount else {
            return nil
        }

        if card.finished {
            guard let completed = item.completed,
                  completed <= now,
                  (try? PlanPolicy.validateDate(completed)) != nil else {
                return nil
            }
        } else if !parts.isEmpty {
            guard parts.allSatisfy({ (try? PlanPolicy.validateDate($0.day)) != nil }) else {
                return nil
            }
        } else if let start = item.planned ?? card.inheritedDay {
            guard (try? PlanPolicy.validateDate(start)) != nil else {
                return nil
            }
            if let end = card.explicitEnd {
                guard end >= start, (try? PlanPolicy.validateDate(end)) != nil else { return nil }
            }
        }

        let current = TaskBoardPeriod(unit: preferred.unit, focus: preferred.focus, subset: .period)
        if current.metrics(for: card, now: now).inPeriod {
            return current
        }

        if card.finished, let completed = item.completed {
            return resolved(unit: preferred.unit, date: completed, card: card, now: now)
        }

        if !parts.isEmpty {
            let calendar = PlanPolicy.calendar
            let today = calendar.startOfDay(for: now)
            let days = parts.compactMap { $0.displayDay(in: calendar) }
            guard days.count == parts.count, let target = days.first(where: { $0 >= today }) ?? days.last else {
                return nil
            }
            return resolved(unit: preferred.unit, date: target, card: card, now: now)
        }

        if let target = item.planned ?? card.inheritedDay ?? card.deadline {
            return resolved(unit: preferred.unit, date: target, card: card, now: now)
        }

        let unscheduled = TaskBoardPeriod(unit: preferred.unit, focus: preferred.focus, subset: .unscheduled)
        guard (try? unscheduled.validate()) != nil,
              unscheduled.metrics(for: card, now: now).unscheduled else {
            return nil
        }
        return unscheduled
    }

    private static func resolved(
        unit: TaskBoardPeriod.Unit,
        date: Date,
        card: TaskBoardScope.Card,
        now: Date
    ) -> TaskBoardPeriod? {
        guard (try? PlanPolicy.validateDate(date)) != nil else {
            return nil
        }
        let focus = PlanPolicy.calendar.startOfDay(for: date)
        let candidate = TaskBoardPeriod(unit: unit, focus: focus)
        guard (try? candidate.validate()) != nil,
              candidate.metrics(for: card, now: now).inPeriod else {
            return nil
        }
        return candidate
    }
}
