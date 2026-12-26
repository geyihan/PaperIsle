import Foundation
import IsleCore

private enum TrendComparisonConfig {
    static let yearStep = 1
    static let percentScale = Double(PlanPolicy.percent)
    static let uncomparableLabel = "不可比"
    static let noBaselineLabel = "无基数"
    static let positivePrefix = "+"
    static let percentSuffix = "%"
    static let wholeNumberFormat = "%.0f"
}

extension ReportPeriod {
    func comparison(yearOverYear: Bool) throws -> ReportPeriod? {
        guard unit != .week else { throw PlanPolicy.invalid }
        let shiftedStart = yearOverYear
            ? calendar.date(byAdding: .year, value: -TrendComparisonConfig.yearStep, to: start)
            : calendar.date(byAdding: unit.component, value: -unit.step, to: start)
        guard let shiftedStart else { return nil }
        let priorStart = calendar.startOfDay(for: shiftedStart)
        guard priorStart >= PlanPolicy.earliest,
              let shiftedEnd = calendar.date(byAdding: unit.component, value: unit.step, to: priorStart)
        else { return nil }
        let priorEnd = calendar.startOfDay(for: shiftedEnd)
        guard priorStart < priorEnd else { return nil }

        if now >= end {
            return try ReportPeriod(unit: unit, focus: priorStart, now: now, zone: calendar.timeZone)
        }

        guard let startOrdinal = calendar.ordinality(of: .day, in: .era, for: start),
              let nowOrdinal = calendar.ordinality(of: .day, in: .era, for: now)
        else { return nil }
        let dayOrdinal = nowOrdinal - startOrdinal
        guard dayOrdinal >= 0,
              let priorDay = calendar.date(byAdding: .day, value: dayOrdinal, to: priorStart),
              priorDay >= priorStart, priorDay < priorEnd
        else { return nil }

        let wallClock = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        var target = calendar.dateComponents([.era, .year, .month, .day], from: priorDay)
        target.hour = wallClock.hour
        target.minute = wallClock.minute
        target.second = wallClock.second
        target.nanosecond = wallClock.nanosecond

        guard let priorNow = calendar.date(from: target),
              priorNow >= priorStart, priorNow < priorEnd,
              priorNow >= PlanPolicy.earliest, calendar.isDate(priorNow, inSameDayAs: priorDay),
              calendar.dateComponents([.hour, .minute, .second], from: priorNow)
                  == calendar.dateComponents([.hour, .minute, .second], from: now)
        else { return nil }
        return try ReportPeriod(unit: unit, focus: priorStart, now: priorNow, zone: calendar.timeZone)
    }

    static func change(current: Int, previous: Int?) -> String {
        guard let previous, current >= 0, previous >= 0 else {
            return TrendComparisonConfig.uncomparableLabel
        }
        guard previous > 0 else {
            return TrendComparisonConfig.noBaselineLabel
        }
        let percent = ((Double(current) - Double(previous)) / Double(previous)) * TrendComparisonConfig.percentScale
        let rounded = percent.rounded()
        let normalized = rounded == 0 ? 0 : rounded
        let sign = normalized > 0 ? TrendComparisonConfig.positivePrefix : ""
        let formatted = String(format: TrendComparisonConfig.wholeNumberFormat, normalized)
        return "\(sign)\(formatted)\(TrendComparisonConfig.percentSuffix)"
    }
}
