import Foundation
import IsleCore

/// Pure value-type reference to a library document (library UUID + document UUID),
/// keeping `IslePlanning` strictly dependent on `IsleCore` only.
package struct GoalDocumentRef: Codable, Hashable, Sendable {
    package let library: UUID
    package let document: UUID

    package init(library: UUID, document: UUID) {
        self.library = library
        self.document = document
    }
}

// MARK: - Civil Week & Cycle Calendar

/// Civil week key (`YYYY-MM-DD`, always a Gregorian Monday) and exact
/// calendar boundaries for a goal cycle pinned to its own time zone.
package struct GoalWeekWindow: Equatable, Hashable, Sendable, Identifiable {
    /// 1-based week index (`1...executionWeeks` for execution weeks;
    /// `executionWeeks + 1` for the first review week).
    package let index: Int
    package let weekKey: String
    /// Local Monday 00:00:00 in the cycle time zone.
    package let start: Date
    /// Next Monday 00:00:00 in the cycle time zone (exclusive upper bound).
    package let endExclusive: Date
    /// Local Sunday date (start of the 7th day) for display.
    package let lastDay: Date
    package let isReviewWeek: Bool

    package var id: Int { index }

    package func contains(_ instant: Date) -> Bool {
        instant >= start && instant < endExclusive
    }
}

package struct GoalZoneComparison: Equatable, Sendable {
    package let cycleTimeZoneID: String
    package let currentTimeZoneID: String
    package let differs: Bool
    package let cycleDateLabel: String
    package let currentDateLabel: String
    package let cycleWeekIndex: Int?
    package let currentWeekIndex: Int?
    package let uniqueMatch: Bool
}

package enum GoalCycleCalendar {
    private static let keyFormat = "%04d-%02d-%02d"
    private static let keyLength = 10
    private static let civilFields: Set<Calendar.Component> = [.year, .month, .day]

    package static func calendar(in zone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        cal.firstWeekday = PlanningCalendar.monday
        return cal
    }

    package static func formatDayKey(_ date: Date, in zone: TimeZone) -> String {
        let cal = calendar(in: zone)
        let parts = cal.dateComponents(civilFields, from: date)
        return String(format: keyFormat, parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Snaps any date to the civil Monday (`YYYY-MM-DD`) of its week in `zone`.
    package static func mondayKey(containing date: Date, in zone: TimeZone) throws -> String {
        try GoalCyclePolicy.validateDate(date, field: "开始周")
        let cal = calendar(in: zone)
        guard let week = cal.dateInterval(of: .weekOfYear, for: date) else {
            throw GoalCyclePolicy.ValidationError(field: "开始周", message: "无法解析所在周的周一日期。")
        }
        let key = formatDayKey(week.start, in: zone)
        _ = try decodeMonday(key, in: zone)
        return key
    }

    /// Decodes a `YYYY-MM-DD` civil Monday key into local midnight in `zone`.
    package static func decodeMonday(_ key: String, in zone: TimeZone, field: String = "开始周") throws -> Date {
        guard key.utf8.count == keyLength else {
            throw GoalCyclePolicy.ValidationError(field: field, message: "日期格式须为 YYYY-MM-DD。")
        }
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              Policy.PlanSource.years.contains(year) else {
            throw GoalCyclePolicy.ValidationError(field: field, message: "日期无效或超出允许年份范围。")
        }
        let cal = calendar(in: zone)
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 0
        components.minute = 0
        components.second = 0
        guard let date = cal.date(from: components) else {
            throw GoalCyclePolicy.ValidationError(field: field, message: "无法在目标时区解析该日期。")
        }
        let start = cal.startOfDay(for: date)
        guard formatDayKey(start, in: zone) == key else {
            throw GoalCyclePolicy.ValidationError(field: field, message: "日期不存在或与公历不匹配。")
        }
        guard cal.component(.weekday, from: start) == PlanningCalendar.monday else {
            throw GoalCyclePolicy.ValidationError(field: field, message: "开始日期必须折算为周一。")
        }
        try GoalCyclePolicy.validateDate(start, field: field)
        return start
    }

    /// Adds `weeks` civil weeks using GMT civil arithmetic, then resolves local
    /// midnight in `zone` so DST transitions never shift a Monday into Sunday.
    package static func shiftMonday(_ startKey: String, byWeeks offset: Int, in zone: TimeZone) throws -> (key: String, start: Date) {
        let base = try decodeMonday(startKey, in: zone)
        let localCal = calendar(in: zone)
        var gmtCal = Calendar(identifier: .gregorian)
        gmtCal.timeZone = .gmt
        gmtCal.firstWeekday = PlanningCalendar.monday
        let parts = localCal.dateComponents(civilFields, from: base)
        let (days, overflow) = offset.multipliedReportingOverflow(by: PlanningCalendar.weekDays)
        guard !overflow, let gmtDay = gmtCal.date(from: parts),
              let shiftedGMT = gmtCal.date(byAdding: .day, value: days, to: gmtDay) else {
            throw GoalCyclePolicy.ValidationError(field: "执行周数", message: "周期日期运算超出有效范围。")
        }
        let shiftedParts = gmtCal.dateComponents(civilFields, from: shiftedGMT)
        let key = String(format: keyFormat, shiftedParts.year ?? 0, shiftedParts.month ?? 0, shiftedParts.day ?? 0)
        let resolved = try decodeMonday(key, in: zone, field: "执行周数")
        return (key, resolved)
    }

    package static func civilDayOffset(_ mondayKey: String, days: Int, in zone: TimeZone) throws -> (key: String, date: Date) {
        let base = try decodeMonday(mondayKey, in: zone)
        let localCal = calendar(in: zone)
        var gmtCal = Calendar(identifier: .gregorian)
        gmtCal.timeZone = .gmt
        let parts = localCal.dateComponents(civilFields, from: base)
        guard let gmtDay = gmtCal.date(from: parts),
              let shiftedGMT = gmtCal.date(byAdding: .day, value: days, to: gmtDay) else {
            throw GoalCyclePolicy.ValidationError(field: "日期", message: "日期偏移超出有效范围。")
        }
        let shiftedParts = gmtCal.dateComponents(civilFields, from: shiftedGMT)
        guard let date = localCal.date(from: shiftedParts) else {
            throw GoalCyclePolicy.ValidationError(field: "日期", message: "无法解析目标日期。")
        }
        let start = localCal.startOfDay(for: date)
        try GoalCyclePolicy.validateDate(start, field: "日期")
        let key = String(format: keyFormat, shiftedParts.year ?? 0, shiftedParts.month ?? 0, shiftedParts.day ?? 0)
        return (key, start)
    }

    package static func windows(for cycle: GoalCycle) throws -> [GoalWeekWindow] {
        let zone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        guard GoalCyclePolicy.executionWeeksRange.contains(cycle.executionWeeks) else {
            throw GoalCyclePolicy.ValidationError(field: "执行周数", message: "执行周数须为 \(GoalCyclePolicy.executionWeeksRange.lowerBound) 至 \(GoalCyclePolicy.executionWeeksRange.upperBound) 的正整数。")
        }
        guard GoalCyclePolicy.reviewWeeksRange.contains(cycle.reviewWeeks) else {
            throw GoalCyclePolicy.ValidationError(field: "复盘周数", message: "复盘周数超出支持范围。")
        }
        let total = cycle.executionWeeks + cycle.reviewWeeks
        var result = [GoalWeekWindow]()
        result.reserveCapacity(total)
        for index in 1...total {
            let begin = try shiftMonday(cycle.startWeekKey, byWeeks: index - 1, in: zone)
            let next = try shiftMonday(cycle.startWeekKey, byWeeks: index, in: zone)
            let sunday = try civilDayOffset(begin.key, days: PlanningCalendar.weekDays - 1, in: zone)
            guard next.start > begin.start else {
                throw GoalCyclePolicy.ValidationError(field: "开始周", message: "周期周界无效。")
            }
            result.append(GoalWeekWindow(
                index: index,
                weekKey: begin.key,
                start: begin.start,
                endExclusive: next.start,
                lastDay: sunday.date,
                isReviewWeek: index > cycle.executionWeeks
            ))
        }
        return result
    }

    package static func executionBounds(for cycle: GoalCycle) throws -> (start: Date, endExclusive: Date, lastDay: Date, reviewStart: Date, reviewLastDay: Date?) {
        let all = try windows(for: cycle)
        guard let first = all.first,
              all.count >= cycle.executionWeeks else {
            throw GoalCyclePolicy.ValidationError(field: "执行周数", message: "周期缺少执行周。")
        }
        let lastExec = all[cycle.executionWeeks - 1]
        let reviewWeek = all.count > cycle.executionWeeks ? all[cycle.executionWeeks] : nil
        return (
            start: first.start,
            endExclusive: lastExec.endExclusive,
            lastDay: lastExec.lastDay,
            reviewStart: lastExec.endExclusive,
            reviewLastDay: reviewWeek?.lastDay
        )
    }

    package static func weekIndex(containing instant: Date, in cycle: GoalCycle) throws -> Int? {
        let all = try windows(for: cycle)
        return all.first(where: { $0.contains(instant) })?.index
    }

    /// Checks whether a local wall-clock hour:minute on a civil day exists uniquely
    /// in `zone` (rejects DST spring-forward missing instants and fall-back folds).
    package static func isSchedulableLocalTime(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        in zone: TimeZone
    ) -> Bool {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return false }
        let cal = calendar(in: zone)
        var dayComps = DateComponents()
        dayComps.year = year
        dayComps.month = month
        dayComps.day = day
        guard let dayDate = cal.date(from: dayComps),
              let first = cal.date(bySettingHour: hour, minute: minute, second: 0, of: dayDate,
                                   matchingPolicy: .strict, repeatedTimePolicy: .first),
              let last = cal.date(bySettingHour: hour, minute: minute, second: 0, of: dayDate,
                                  matchingPolicy: .strict, repeatedTimePolicy: .last),
              cal.isDate(first, inSameDayAs: dayDate),
              first == last else {
            return false
        }
        return true
    }

    /// Compares the cycle's anchored time zone with the device's current time zone
    /// so UI can display both dates and pause confirmation when week mapping diverges.
    package static func compareZones(cycle: GoalCycle, at instant: Date, currentZone: TimeZone) throws -> GoalZoneComparison {
        let cycleZone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        let cycleLabel = formatDayKey(instant, in: cycleZone)
        let currentLabel = formatDayKey(instant, in: currentZone)
        let cycleWeek = try weekIndex(containing: instant, in: cycle)
        let currentMonday = try mondayKey(containing: instant, in: currentZone)
        let all = try windows(for: cycle)
        let currentWeek = all.first(where: { $0.weekKey == currentMonday })?.index
        let differs = cycleZone.identifier != currentZone.identifier
        let uniqueMatch = !differs || (cycleWeek == currentWeek && cycleLabel == currentLabel)
        return GoalZoneComparison(
            cycleTimeZoneID: cycleZone.identifier,
            currentTimeZoneID: currentZone.identifier,
            differs: differs,
            cycleDateLabel: cycleLabel,
            currentDateLabel: currentLabel,
            cycleWeekIndex: cycleWeek,
            currentWeekIndex: currentWeek,
            uniqueMatch: uniqueMatch
        )
    }

    /// Two cycles conflict if both occupy active/scheduled execution windows
    /// whose effective execution intervals intersect.
    package static func executionIntervalsOverlap(_ lhs: GoalCycle, _ rhs: GoalCycle) throws -> Bool {
        let a = try effectiveExecutionInterval(for: lhs)
        let b = try effectiveExecutionInterval(for: rhs)
        return a.start < b.endExclusive && b.start < a.endExclusive
    }

    package static func effectiveExecutionInterval(for cycle: GoalCycle) throws -> (start: Date, endExclusive: Date) {
        let bounds = try executionBounds(for: cycle)
        let end = cycle.endedEarlyAt.map { min($0, bounds.endExclusive) } ?? bounds.endExclusive
        return (bounds.start, max(bounds.start, end))
    }
}

// MARK: - Core Domain Models (Section 13)

package enum GoalCycleStatus: String, Codable, CaseIterable, Sendable {
    case draft
    case scheduled
    case active
    case pendingReview
    case archived

    package var label: String {
        switch self {
        case .draft: "草稿"
        case .scheduled: "待开始"
        case .active: "执行中"
        case .pendingReview: "待复盘"
        case .archived: "已归档"
        }
    }

    package var occupiesPrimarySlot: Bool {
        self == .active || self == .scheduled
    }
}

package struct GoalResourceAssumptions: Codable, Equatable, Sendable {
    package var weeklyBudgetMinutes: Int?
    package var excludedTimeNote: String
    package var primaryRiskNote: String

    package init(
        weeklyBudgetMinutes: Int? = nil,
        excludedTimeNote: String = "",
        primaryRiskNote: String = ""
    ) {
        self.weeklyBudgetMinutes = weeklyBudgetMinutes
        self.excludedTimeNote = excludedTimeNote
        self.primaryRiskNote = primaryRiskNote
    }

    package func validate() throws {
        if let minutes = weeklyBudgetMinutes {
            guard GoalCyclePolicy.weeklyBudgetMinutesRange.contains(minutes) else {
                throw GoalCyclePolicy.ValidationError(
                    field: "每周可投入量",
                    message: "须在 \(GoalCyclePolicy.weeklyBudgetMinutesRange.lowerBound) 至 \(GoalCyclePolicy.weeklyBudgetMinutesRange.upperBound) 分钟之间。"
                )
            }
        }
        _ = try GoalCyclePolicy.validateMultiLine(excludedTimeNote, field: "排除时间", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(primaryRiskNote, field: "主要风险", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
    }
}

package struct GoalCycle: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package var title: String
    package var theme: String
    package var timeZoneID: String
    /// Civil Monday `YYYY-MM-DD` in `timeZoneID`.
    package var startWeekKey: String
    package var executionWeeks: Int
    package var reviewWeeks: Int
    package var status: GoalCycleStatus
    package var activatedAt: Date?
    package var endedEarlyAt: Date?
    package var endReason: String?
    package var visionSummary: String
    package var visionNoteKey: GoalDocumentRef?
    package var resourceAssumptions: GoalResourceAssumptions
    package var checkpointWeeks: [Int]
    package var referenceExecutionPercent: Double?
    package var revision: Int
    package var sourceCycleID: UUID?
    package var clearedRemoteEvidence: Bool
    package var createdAt: Date
    package var updatedAt: Date

    package init(
        id: UUID = UUID(),
        title: String,
        theme: String = "",
        timeZoneID: String = TimeZone.current.identifier,
        startWeekKey: String,
        executionWeeks: Int = GoalCyclePolicy.defaultExecutionWeeks,
        reviewWeeks: Int = GoalCyclePolicy.defaultReviewWeeks,
        status: GoalCycleStatus = .draft,
        activatedAt: Date? = nil,
        endedEarlyAt: Date? = nil,
        endReason: String? = nil,
        visionSummary: String = "",
        visionNoteKey: GoalDocumentRef? = nil,
        resourceAssumptions: GoalResourceAssumptions = .init(),
        checkpointWeeks: [Int] = GoalCyclePolicy.defaultCheckpointWeeks,
        referenceExecutionPercent: Double? = nil,
        revision: Int = 1,
        sourceCycleID: UUID? = nil,
        clearedRemoteEvidence: Bool = false,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.title = title
        self.theme = theme
        self.timeZoneID = timeZoneID
        self.startWeekKey = startWeekKey
        self.executionWeeks = executionWeeks
        self.reviewWeeks = reviewWeeks
        self.status = status
        self.activatedAt = activatedAt
        self.endedEarlyAt = endedEarlyAt
        self.endReason = endReason
        self.visionSummary = visionSummary
        self.visionNoteKey = visionNoteKey
        self.resourceAssumptions = resourceAssumptions
        self.checkpointWeeks = checkpointWeeks
        self.referenceExecutionPercent = referenceExecutionPercent
        self.revision = revision
        self.sourceCycleID = sourceCycleID
        self.clearedRemoteEvidence = clearedRemoteEvidence
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    package func validate() throws {
        _ = try GoalCyclePolicy.validateSingleLine(title, field: "周期名称", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
        _ = try GoalCyclePolicy.validateSingleLine(theme, field: "周期主题", limit: GoalCyclePolicy.maxTheme, allowEmpty: true)
        let zone = try GoalCyclePolicy.validateTimeZone(timeZoneID, field: "周期时区")
        _ = try GoalCycleCalendar.decodeMonday(startWeekKey, in: zone, field: "开始周")
        guard GoalCyclePolicy.executionWeeksRange.contains(executionWeeks) else {
            throw GoalCyclePolicy.ValidationError(field: "执行周数", message: "执行周数须为 \(GoalCyclePolicy.executionWeeksRange.lowerBound) 至 \(GoalCyclePolicy.executionWeeksRange.upperBound) 的正整数。")
        }
        guard GoalCyclePolicy.reviewWeeksRange.contains(reviewWeeks) else {
            throw GoalCyclePolicy.ValidationError(field: "复盘周数", message: "复盘周数须为 \(GoalCyclePolicy.reviewWeeksRange.lowerBound) 至 \(GoalCyclePolicy.reviewWeeksRange.upperBound) 的整数。")
        }
        _ = try GoalCycleCalendar.windows(for: self)
        _ = try GoalCyclePolicy.validateMultiLine(visionSummary, field: "愿景与长期方向", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        try resourceAssumptions.validate()
        for cp in checkpointWeeks {
            guard (1...executionWeeks).contains(cp) else {
                throw GoalCyclePolicy.ValidationError(field: "阶段检查周", message: "检查周 \(cp) 超出执行周范围（1-\(executionWeeks)）。")
            }
        }
        guard Set(checkpointWeeks).count == checkpointWeeks.count else {
            throw GoalCyclePolicy.ValidationError(field: "阶段检查周", message: "存在重复的阶段检查周。")
        }
        if let ref = referenceExecutionPercent {
            try GoalCyclePolicy.validateFinite(ref, field: "参考执行线")
            guard (1.0...100.0).contains(ref) else {
                throw GoalCyclePolicy.ValidationError(field: "参考执行线", message: "须在 1 至 100 之间。")
            }
        }
        guard GoalCyclePolicy.revisionRange.contains(revision) else {
            throw GoalCyclePolicy.ValidationError(field: "周期版本", message: "版本号必须为正整数。")
        }
        try GoalCyclePolicy.validateDate(createdAt, field: "创建时间")
        try GoalCyclePolicy.validateDate(updatedAt, field: "更新时间")
        if let activatedAt { try GoalCyclePolicy.validateDate(activatedAt, field: "启用时间") }
        if let endedEarlyAt {
            try GoalCyclePolicy.validateDate(endedEarlyAt, field: "提前结束时间")
            _ = try GoalCyclePolicy.validateSingleLine(endReason ?? "", field: "提前结束原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        }
    }

    /// Evaluates dynamic lifecycle state at `now` without mutating persisted history.
    package func effectiveStatus(at now: Date) -> GoalCycleStatus {
        guard status == .scheduled || status == .active else { return status }
        guard let bounds = try? GoalCycleCalendar.executionBounds(for: self) else { return status }
        if let endedEarlyAt, now >= endedEarlyAt { return .pendingReview }
        if now >= bounds.endExclusive { return .pendingReview }
        if status == .scheduled && now >= bounds.start { return .active }
        return status
    }
}

// MARK: - Goal, Metric, Milestone, Revision

package enum GoalStatus: String, Codable, CaseIterable, Sendable {
    case active
    case paused
    case achieved
    case terminated

    package var label: String {
        switch self {
        case .active: "进行中"
        case .paused: "已暂停"
        case .achieved: "已达成"
        case .terminated: "已终止"
        }
    }

    package var acceptsNewRecommendations: Bool { self == .active }
}

package enum GoalMetricKind: String, Codable, CaseIterable, Sendable {
    case count
    case increase
    case decrease
    case milestone
    case habit
    case manual

    package var label: String {
        switch self {
        case .count: "数量累计"
        case .increase: "数值提升"
        case .decrease: "数值降低"
        case .milestone: "里程碑"
        case .habit: "持续行为"
        case .manual: "人工验收"
        }
    }
}

package struct GoalMetric: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package var name: String
    package var kind: GoalMetricKind
    package var unit: String
    package var required: Bool
    /// Used by `increase` and `decrease`.
    package var startValue: Double?
    /// Used by `increase` and `decrease`.
    package var targetValue: Double?
    /// Used by `count` (positive integer).
    package var targetCount: Int?
    /// Used by `habit` (weekly target count, positive integer).
    package var weeklyTargetCount: Int?
    /// When true, deliverables/verdicts missing evidence remain `.pendingVerification`.
    package var requiresEvidence: Bool
    package var collectionMethod: String
    package var checkWeeks: [Int]

    package init(
        id: UUID = UUID(),
        name: String,
        kind: GoalMetricKind,
        unit: String = "",
        required: Bool = true,
        startValue: Double? = nil,
        targetValue: Double? = nil,
        targetCount: Int? = nil,
        weeklyTargetCount: Int? = nil,
        requiresEvidence: Bool = false,
        collectionMethod: String = "",
        checkWeeks: [Int] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.unit = unit
        self.required = required
        self.startValue = startValue
        self.targetValue = targetValue
        self.targetCount = targetCount
        self.weeklyTargetCount = weeklyTargetCount
        self.requiresEvidence = requiresEvidence
        self.collectionMethod = collectionMethod
        self.checkWeeks = checkWeeks
    }

    package func validate(executionWeeks: Int) throws {
        _ = try GoalCyclePolicy.validateSingleLine(name, field: "指标名称", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        _ = try GoalCyclePolicy.validateSingleLine(unit, field: "指标单位", limit: GoalCyclePolicy.maxUnit, allowEmpty: kind == .milestone || kind == .manual)
        _ = try GoalCyclePolicy.validateSingleLine(collectionMethod, field: "采集方式", limit: GoalCyclePolicy.maxShortText, allowEmpty: true)
        for week in checkWeeks {
            guard (1...executionWeeks).contains(week) else {
                throw GoalCyclePolicy.ValidationError(field: "检查周", message: "第 \(week) 周超出周期范围。")
            }
        }
        switch kind {
        case .count:
            guard let targetCount, GoalCyclePolicy.countTargetRange.contains(targetCount) else {
                throw GoalCyclePolicy.ValidationError(field: "目标数量", message: "数量累计指标的目标数量须为正整数。")
            }
        case .increase:
            guard let startValue, let targetValue else {
                throw GoalCyclePolicy.ValidationError(field: "起始值与目标值", message: "数值提升指标必须填写起始值与目标值。")
            }
            try GoalCyclePolicy.validateMetricNumber(startValue, field: "起始值")
            try GoalCyclePolicy.validateMetricNumber(targetValue, field: "目标值")
            guard targetValue > startValue else {
                throw GoalCyclePolicy.ValidationError(field: "目标值", message: "数值提升指标的目标值必须高于起始值（不能相等或反向）。")
            }
        case .decrease:
            guard let startValue, let targetValue else {
                throw GoalCyclePolicy.ValidationError(field: "起始值与目标值", message: "数值降低指标必须填写起始值与目标值。")
            }
            try GoalCyclePolicy.validateMetricNumber(startValue, field: "起始值")
            try GoalCyclePolicy.validateMetricNumber(targetValue, field: "目标值")
            guard targetValue < startValue else {
                throw GoalCyclePolicy.ValidationError(field: "目标值", message: "数值降低指标的目标值必须低于起始值（不能相等或反向）。")
            }
        case .habit:
            guard let weeklyTargetCount, GoalCyclePolicy.habitWeeklyTargetRange.contains(weeklyTargetCount) else {
                throw GoalCyclePolicy.ValidationError(field: "每周次数", message: "持续行为指标的每周目标次数须为正整数。")
            }
        case .milestone, .manual:
            break
        }
    }
}

package struct GoalMilestone: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package var weekIndex: Int
    package var title: String
    package var expectedValue: Double?
    package var expectedLabel: String
    package var acceptanceCriteria: String
    package var required: Bool
    package var verdict: GoalVerdict
    package var verifiedAt: Date?
    package var evidenceSummary: String
    package var evidenceDocumentKey: GoalDocumentRef?
    package var linkedTaskID: UUID?

    package init(
        id: UUID = UUID(),
        weekIndex: Int,
        title: String,
        expectedValue: Double? = nil,
        expectedLabel: String = "",
        acceptanceCriteria: String = "",
        required: Bool = true,
        verdict: GoalVerdict = .pendingVerification,
        verifiedAt: Date? = nil,
        evidenceSummary: String = "",
        evidenceDocumentKey: GoalDocumentRef? = nil,
        linkedTaskID: UUID? = nil
    ) {
        self.id = id
        self.weekIndex = weekIndex
        self.title = title
        self.expectedValue = expectedValue
        self.expectedLabel = expectedLabel
        self.acceptanceCriteria = acceptanceCriteria
        self.required = required
        self.verdict = verdict
        self.verifiedAt = verifiedAt
        self.evidenceSummary = evidenceSummary
        self.evidenceDocumentKey = evidenceDocumentKey
        self.linkedTaskID = linkedTaskID
    }

    package var hasEvidence: Bool {
        evidenceDocumentKey != nil || !evidenceSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    package func validate(executionWeeks: Int) throws {
        guard (1...executionWeeks).contains(weekIndex) else {
            throw GoalCyclePolicy.ValidationError(field: "里程碑周次", message: "须在第 1 至第 \(executionWeeks) 周内。")
        }
        _ = try GoalCyclePolicy.validateSingleLine(title, field: "里程碑名称", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        _ = try GoalCyclePolicy.validateSingleLine(expectedLabel, field: "阶段预期", limit: GoalCyclePolicy.maxShortText, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(acceptanceCriteria, field: "验收依据", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(evidenceSummary, field: "核验说明", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        if let expectedValue { try GoalCyclePolicy.validateMetricNumber(expectedValue, field: "阶段预期值") }
        if let verifiedAt { try GoalCyclePolicy.validateDate(verifiedAt, field: "验收时间") }
    }
}

package struct GoalRevision: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let version: Int
    package let changedAt: Date
    package let reason: String
    package let previousMetric: GoalMetric
    package let newMetric: GoalMetric
    package let previousAcceptanceCriteria: String
    package let newAcceptanceCriteria: String
    package let observedSummaryAtChange: String
    package let unitIncompatible: Bool

    package init(
        id: UUID = UUID(),
        version: Int,
        changedAt: Date,
        reason: String,
        previousMetric: GoalMetric,
        newMetric: GoalMetric,
        previousAcceptanceCriteria: String,
        newAcceptanceCriteria: String,
        observedSummaryAtChange: String,
        unitIncompatible: Bool
    ) {
        self.id = id
        self.version = version
        self.changedAt = changedAt
        self.reason = reason
        self.previousMetric = previousMetric
        self.newMetric = newMetric
        self.previousAcceptanceCriteria = previousAcceptanceCriteria
        self.newAcceptanceCriteria = newAcceptanceCriteria
        self.observedSummaryAtChange = observedSummaryAtChange
        self.unitIncompatible = unitIncompatible
    }

    package func validate(executionWeeks: Int) throws {
        guard version >= 2 else {
            throw GoalCyclePolicy.ValidationError(field: "修订版本", message: "修订版本号无效。")
        }
        try GoalCyclePolicy.validateDate(changedAt, field: "变更时间")
        _ = try GoalCyclePolicy.validateSingleLine(reason, field: "调整理由", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        try previousMetric.validate(executionWeeks: executionWeeks)
        try newMetric.validate(executionWeeks: executionWeeks)
    }
}

package struct GoalItem: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let cycleID: UUID
    package var title: String
    package var domain: String
    package var sortOrder: Int
    package var expectedOutcome: String
    package var acceptanceCriteria: String
    package var description: String
    package var targetWeek: Int
    package var status: GoalStatus
    package var statusChangedAt: Date?
    package var statusReason: String?
    // Private motivation fields: excluded from external/default report exports.
    package var motivation: String
    package var willingInvestment: String
    package var tradeoffs: String
    package var primaryMetric: GoalMetric
    package var originalPrimaryMetric: GoalMetric
    package var supplementalMetrics: [GoalMetric]
    package var milestones: [GoalMilestone]
    package var dependenciesNote: String
    package var blockerNote: String
    package var contingencyNote: String
    package var materialKeys: [GoalDocumentRef]
    package var linkedProjectIDs: [String]
    package var version: Int
    package var revisions: [GoalRevision]
    package var createdAt: Date
    package var updatedAt: Date

    package init(
        id: UUID = UUID(),
        cycleID: UUID,
        title: String,
        domain: String = "",
        sortOrder: Int = 0,
        expectedOutcome: String,
        acceptanceCriteria: String,
        description: String = "",
        targetWeek: Int,
        status: GoalStatus = .active,
        statusChangedAt: Date? = nil,
        statusReason: String? = nil,
        motivation: String = "",
        willingInvestment: String = "",
        tradeoffs: String = "",
        primaryMetric: GoalMetric,
        originalPrimaryMetric: GoalMetric? = nil,
        supplementalMetrics: [GoalMetric] = [],
        milestones: [GoalMilestone] = [],
        dependenciesNote: String = "",
        blockerNote: String = "",
        contingencyNote: String = "",
        materialKeys: [GoalDocumentRef] = [],
        linkedProjectIDs: [String] = [],
        version: Int = 1,
        revisions: [GoalRevision] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.cycleID = cycleID
        self.title = title
        self.domain = domain
        self.sortOrder = sortOrder
        self.expectedOutcome = expectedOutcome
        self.acceptanceCriteria = acceptanceCriteria
        self.description = description
        self.targetWeek = targetWeek
        self.status = status
        self.statusChangedAt = statusChangedAt
        self.statusReason = statusReason
        self.motivation = motivation
        self.willingInvestment = willingInvestment
        self.tradeoffs = tradeoffs
        self.primaryMetric = primaryMetric
        self.originalPrimaryMetric = originalPrimaryMetric ?? primaryMetric
        self.supplementalMetrics = supplementalMetrics
        self.milestones = milestones
        self.dependenciesNote = dependenciesNote
        self.blockerNote = blockerNote
        self.contingencyNote = contingencyNote
        self.materialKeys = materialKeys
        self.linkedProjectIDs = linkedProjectIDs
        self.version = version
        self.revisions = revisions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Observation versions are one-based. A timestamp is the fallback for
    /// older archives that predate the explicit version stamp.
    package func primaryVersion(at time: Date) -> Int {
        (revisions.firstIndex { $0.changedAt > time } ?? revisions.count) + 1
    }

    package func metric(for observation: GoalObservation) -> GoalMetric? {
        guard observation.goalID == id, observation.cycleID == cycleID else { return nil }
        if let supplemental = supplementalMetrics.first(where: { $0.id == observation.metricID }) {
            return observation.primaryMetricVersion == nil ? supplemental : nil
        }
        let position = observation.primaryMetricVersion ?? primaryVersion(at: observation.effectiveAt)
        guard position > 0, position <= revisions.count + 1 else { return nil }
        let index = position - 1
        // An already recorded value can share an exact clock tick with a
        // subsequent unit change. Its persisted version removes the ambiguity.
        if index > 0, observation.effectiveAt < revisions[index - 1].changedAt { return nil }
        if index < revisions.count, observation.effectiveAt > revisions[index].changedAt { return nil }
        let metric = index == revisions.count ? primaryMetric : revisions[index].previousMetric
        return metric.id == observation.metricID ? metric : nil
    }

    package func validate(executionWeeks: Int) throws {
        _ = try GoalCyclePolicy.validateSingleLine(title, field: "目标名称", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
        _ = try GoalCyclePolicy.validateSingleLine(domain, field: "目标领域", limit: GoalCyclePolicy.maxDomain, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(expectedOutcome, field: "期望结果", limit: GoalCyclePolicy.maxNote, allowEmpty: false)
        _ = try GoalCyclePolicy.validateMultiLine(acceptanceCriteria, field: "验收条件", limit: GoalCyclePolicy.maxNote, allowEmpty: false)
        _ = try GoalCyclePolicy.validateMultiLine(description, field: "目标描述", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        guard (1...executionWeeks).contains(targetWeek) else {
            throw GoalCyclePolicy.ValidationError(field: "截止周", message: "截止周须在 1 至 \(executionWeeks) 之间。")
        }
        _ = try GoalCyclePolicy.validateMultiLine(motivation, field: "动机", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(willingInvestment, field: "愿意投入", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(tradeoffs, field: "需要减少", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(dependenciesNote, field: "依赖说明", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(blockerNote, field: "阻塞原因", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(contingencyNote, field: "预案", limit: GoalCyclePolicy.maxNote, allowEmpty: true)

        try primaryMetric.validate(executionWeeks: executionWeeks)
        try originalPrimaryMetric.validate(executionWeeks: executionWeeks)
        guard supplementalMetrics.count <= GoalCyclePolicy.maxSupplementalMetrics else {
            throw GoalCyclePolicy.ValidationError(field: "补充指标", message: "最多允许 \(GoalCyclePolicy.maxSupplementalMetrics) 个补充指标。")
        }
        var metricIDs = Set([primaryMetric.id])
        for metric in supplementalMetrics {
            guard metricIDs.insert(metric.id).inserted else {
                throw GoalCyclePolicy.ValidationError(field: "补充指标", message: "指标标识重复。")
            }
            try metric.validate(executionWeeks: executionWeeks)
        }
        guard milestones.count <= GoalCyclePolicy.maxMilestonesPerGoal else {
            throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "最多允许 \(GoalCyclePolicy.maxMilestonesPerGoal) 个里程碑。")
        }
        var milestoneIDs = Set<UUID>()
        for milestone in milestones {
            guard milestoneIDs.insert(milestone.id).inserted else {
                throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "里程碑标识重复。")
            }
            try milestone.validate(executionWeeks: executionWeeks)
        }
        guard materialKeys.count <= GoalCyclePolicy.maxMaterialsPerGoal,
              Set(materialKeys).count == materialKeys.count else {
            throw GoalCyclePolicy.ValidationError(field: "关联资料", message: "关联资料重复或超过上限（\(GoalCyclePolicy.maxMaterialsPerGoal)）。")
        }
        guard linkedProjectIDs.count <= GoalCyclePolicy.maxLinkedProjectsPerGoal,
              Set(linkedProjectIDs).count == linkedProjectIDs.count else {
            throw GoalCyclePolicy.ValidationError(field: "关联项目", message: "关联项目重复或超过上限（\(GoalCyclePolicy.maxLinkedProjectsPerGoal)）。")
        }
        guard revisions.count <= GoalCyclePolicy.maxRevisionsPerGoal, version == revisions.count + 1,
              Set(revisions.map(\.id)).count == revisions.count else {
            throw GoalCyclePolicy.ValidationError(field: "目标版本", message: "修订记录无效或超过上限。")
        }
        var prior = originalPrimaryMetric
        var lastChange = Date.distantPast
        for (index, rev) in revisions.enumerated() {
            try rev.validate(executionWeeks: executionWeeks)
            guard rev.version == index + 2, rev.previousMetric == prior,
                  rev.changedAt >= lastChange,
                  rev.unitIncompatible == !GoalMetricEngine.areUnitsCompatible(prior, rev.newMetric),
                  !supplementalMetrics.contains(where: { $0.id == prior.id }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标版本", message: "修订时间、原指标或指标标识与历史版本不符。")
            }
            prior = rev.newMetric
            lastChange = rev.changedAt
        }
        guard revisions.isEmpty || prior == primaryMetric else {
            throw GoalCyclePolicy.ValidationError(field: "目标版本", message: "当前指标与最后一条修订记录不符。")
        }
        try GoalCyclePolicy.validateDate(createdAt, field: "创建时间")
        try GoalCyclePolicy.validateDate(updatedAt, field: "更新时间")
        if let statusChangedAt { try GoalCyclePolicy.validateDate(statusChangedAt, field: "状态变更时间") }
    }
}

// MARK: - Observations & Evidence

package enum GoalVerdict: String, Codable, CaseIterable, Sendable {
    case pendingVerification
    case passed
    case failed
    case revoked

    package var label: String {
        switch self {
        case .pendingVerification: "待验证"
        case .passed: "通过"
        case .failed: "未通过"
        case .revoked: "已撤回"
        }
    }
}

package enum GoalObservationKind: String, Codable, CaseIterable, Sendable {
    case deliverable
    case numeric
    case habitCount
    case manualVerdict
    case milestoneVerdict
}

package enum GoalSourceOrigin: String, Codable, CaseIterable, Sendable {
    case local
    case markdown
    case omniFocus

    package var label: String {
        switch self {
        case .local: "纸屿本地"
        case .markdown: "Markdown 待办"
        case .omniFocus: "OmniFocus"
        }
    }
}

package struct GoalObservationCorrection: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let correctedAt: Date
    package let reason: String
    package let previousValue: Double?
    package let newValue: Double?
    package let previousCount: Int?
    package let newCount: Int?
    package let previousVerdict: GoalVerdict
    package let newVerdict: GoalVerdict
    package let version: Int

    package init(
        id: UUID = UUID(),
        correctedAt: Date,
        reason: String,
        previousValue: Double? = nil,
        newValue: Double? = nil,
        previousCount: Int? = nil,
        newCount: Int? = nil,
        previousVerdict: GoalVerdict,
        newVerdict: GoalVerdict,
        version: Int
    ) {
        self.id = id
        self.correctedAt = correctedAt
        self.reason = reason
        self.previousValue = previousValue
        self.newValue = newValue
        self.previousCount = previousCount
        self.newCount = newCount
        self.previousVerdict = previousVerdict
        self.newVerdict = newVerdict
        self.version = version
    }

    package func validate() throws {
        try GoalCyclePolicy.validateDate(correctedAt, field: "更正时间")
        _ = try GoalCyclePolicy.validateSingleLine(reason, field: "更正原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        if let previousValue { try GoalCyclePolicy.validateFinite(previousValue, field: "前值") }
        if let newValue { try GoalCyclePolicy.validateFinite(newValue, field: "新值") }
        guard version >= 2 else {
            throw GoalCyclePolicy.ValidationError(field: "更正版本", message: "版本号无效。")
        }
    }
}

package struct GoalObservation: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let cycleID: UUID
    package let goalID: UUID
    package let metricID: UUID
    package let kind: GoalObservationKind
    package var primaryMetricVersion: Int?
    /// Stable identity for deliverables so re-submission deduplicates and
    /// re-verification preserves identity.
    package var deliverableKey: String?
    package var milestoneID: UUID?
    package var effectiveAt: Date
    package var recordedAt: Date
    package var value: Double?
    package var count: Int?
    package var unit: String
    package var verdict: GoalVerdict
    package var note: String
    package var evidenceSummary: String
    package var evidenceDocumentKey: GoalDocumentRef?
    package var linkedTaskID: UUID?
    package var sourceOrigin: GoalSourceOrigin
    package var remoteSourceID: String?
    package var isOutsideCycle: Bool
    package var version: Int
    package var corrections: [GoalObservationCorrection]

    package init(
        id: UUID = UUID(),
        cycleID: UUID,
        goalID: UUID,
        metricID: UUID,
        kind: GoalObservationKind,
        deliverableKey: String? = nil,
        milestoneID: UUID? = nil,
        effectiveAt: Date,
        recordedAt: Date,
        value: Double? = nil,
        count: Int? = nil,
        unit: String = "",
        verdict: GoalVerdict,
        note: String = "",
        evidenceSummary: String = "",
        evidenceDocumentKey: GoalDocumentRef? = nil,
        linkedTaskID: UUID? = nil,
        sourceOrigin: GoalSourceOrigin = .local,
        remoteSourceID: String? = nil,
        isOutsideCycle: Bool = false,
        version: Int = 1,
        corrections: [GoalObservationCorrection] = []
    ) {
        self.id = id
        self.cycleID = cycleID
        self.goalID = goalID
        self.metricID = metricID
        self.kind = kind
        self.deliverableKey = deliverableKey
        self.milestoneID = milestoneID
        self.effectiveAt = effectiveAt
        self.recordedAt = recordedAt
        self.value = value
        self.count = count
        self.unit = unit
        self.verdict = verdict
        self.note = note
        self.evidenceSummary = evidenceSummary
        self.evidenceDocumentKey = evidenceDocumentKey
        self.linkedTaskID = linkedTaskID
        self.sourceOrigin = sourceOrigin
        self.remoteSourceID = remoteSourceID
        self.isOutsideCycle = isOutsideCycle
        self.version = version
        self.corrections = corrections
    }

    package var hasEvidence: Bool {
        evidenceDocumentKey != nil || !evidenceSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    package func validate(now: Date? = nil, metric: GoalMetric? = nil) throws {
        try GoalCyclePolicy.validateDate(effectiveAt, field: "发生日期")
        try GoalCyclePolicy.validateDate(recordedAt, field: "记录时间")
        if let now {
            guard recordedAt <= now else {
                throw GoalCyclePolicy.ValidationError(field: "记录时间", message: "记录时间不能晚于当前时间。")
            }
            guard effectiveAt <= now else {
                throw GoalCyclePolicy.ValidationError(field: "发生日期", message: "发生日期不能在未来。")
            }
        }
        if let deliverableKey {
            _ = try GoalCyclePolicy.validateSingleLine(deliverableKey, field: "成果标识", limit: GoalCyclePolicy.maxDeliverableKey, allowEmpty: false)
        }
        _ = try GoalCyclePolicy.validateSingleLine(unit, field: "单位", limit: GoalCyclePolicy.maxUnit, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(note, field: "说明", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(evidenceSummary, field: "验收依据", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        if let value {
            try GoalCyclePolicy.validateMetricNumber(value, field: "观测值")
        }
        if let count, !(0...GoalCyclePolicy.maxObservationCount).contains(count) {
            throw GoalCyclePolicy.ValidationError(field: "次数", message: "须为不超过 \(GoalCyclePolicy.maxObservationCount) 的非负整数。")
        }
        if let metric {
            if !metric.unit.isEmpty, !unit.isEmpty, unit != metric.unit {
                throw GoalCyclePolicy.ValidationError(field: "单位", message: "观测单位「\(unit)」与指标单位「\(metric.unit)」不匹配。")
            }
            switch metric.kind {
            case .increase, .decrease:
                guard kind == .numeric, let value, let start = metric.startValue, let target = metric.targetValue else {
                    throw GoalCyclePolicy.ValidationError(field: "观测值", message: "数值类指标必须提供有效数值。")
                }
                _ = try GoalCyclePolicy.progress(value: value, from: start, to: target)
            case .habit:
                guard kind == .habitCount, count != nil else {
                    throw GoalCyclePolicy.ValidationError(field: "次数", message: "持续行为指标必须提供非负次数。")
                }
            case .count:
                guard kind == .deliverable, deliverableKey != nil || count != nil else {
                    throw GoalCyclePolicy.ValidationError(field: "成果条目", message: "数量累计指标需提供成果标识。")
                }
            case .milestone:
                guard kind == .milestoneVerdict else {
                    throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "观测类型与里程碑不符。")
                }
            case .manual:
                guard kind == .manualVerdict else {
                    throw GoalCyclePolicy.ValidationError(field: "验收", message: "观测类型与人工验收不符。")
                }
            }
        }
        guard corrections.count <= GoalCyclePolicy.maxCorrectionsPerObservation, version == corrections.count + 1 else {
            throw GoalCyclePolicy.ValidationError(field: "观测版本", message: "更正链无效或超过上限。")
        }
        for (index, correction) in corrections.enumerated() {
            try correction.validate()
            guard correction.version == index + 2 else {
                throw GoalCyclePolicy.ValidationError(field: "更正版本", message: "更正版本不连续。")
            }
        }
    }
}

// MARK: - Task Links, Weekly Commitments, Settlements, Reviews

package struct GoalTaskLink: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let cycleID: UUID
    package let goalID: UUID
    package let taskID: UUID
    /// Execution occurrence identity (`PlanItem.reviewIdentity`).
    package let reviewIdentity: UUID
    package let origin: GoalSourceOrigin
    package var remoteID: String?
    /// At most one primary goal per task within a cycle so effort is attributed without double-counting.
    package var isPrimaryGoal: Bool
    /// Optional candidate week (`1...executionWeeks`) in the roadmap; does not alter calendar dates.
    package var candidateWeekIndex: Int?
    package var milestoneID: UUID?
    package var linkedAt: Date
    package var unlinkedAt: Date?
    package var sourceDocumentKey: GoalDocumentRef?
    package var sourceLine: Int?
    package var isKeyAction: Bool
    package var countsAsOutcome: Bool?

    package init(
        id: UUID = UUID(),
        cycleID: UUID,
        goalID: UUID,
        taskID: UUID,
        reviewIdentity: UUID,
        origin: GoalSourceOrigin,
        remoteID: String? = nil,
        isPrimaryGoal: Bool = true,
        candidateWeekIndex: Int? = nil,
        milestoneID: UUID? = nil,
        linkedAt: Date = .now,
        unlinkedAt: Date? = nil,
        sourceDocumentKey: GoalDocumentRef? = nil,
        sourceLine: Int? = nil,
        isKeyAction: Bool = true,
        countsAsOutcome: Bool? = nil
    ) {
        self.id = id
        self.cycleID = cycleID
        self.goalID = goalID
        self.taskID = taskID
        self.reviewIdentity = reviewIdentity
        self.origin = origin
        self.remoteID = remoteID
        self.isPrimaryGoal = isPrimaryGoal
        self.candidateWeekIndex = candidateWeekIndex
        self.milestoneID = milestoneID
        self.linkedAt = linkedAt
        self.unlinkedAt = unlinkedAt
        self.sourceDocumentKey = sourceDocumentKey
        self.sourceLine = sourceLine
        self.isKeyAction = isKeyAction
        self.countsAsOutcome = countsAsOutcome
    }

    package var isActive: Bool { unlinkedAt == nil }

    package func validate(executionWeeks: Int) throws {
        if let week = candidateWeekIndex {
            guard (1...executionWeeks).contains(week) else {
                throw GoalCyclePolicy.ValidationError(field: "候选周", message: "候选周须在 1 至 \(executionWeeks) 之间。")
            }
        }
        if let remoteID {
            _ = try GoalCyclePolicy.validateSingleLine(remoteID, field: "外部标识", limit: GoalCyclePolicy.maxRemoteID, allowEmpty: false)
        }
        try GoalCyclePolicy.validateDate(linkedAt, field: "关联时间")
        if let unlinkedAt { try GoalCyclePolicy.validateDate(unlinkedAt, field: "解除关联时间") }
    }
}

package enum GoalCommitmentCondition: Codable, Equatable, Hashable, Sendable {
    case taskCompletion
    case stageDelivery(criteria: String, requiresEvidence: Bool)
    case repeatCount(target: Int)

    package var label: String {
        switch self {
        case .taskCompletion: "任务完成"
        case .stageDelivery: "阶段交付"
        case .repeatCount(let target): "达到 \(target) 次"
        }
    }

    package func validate() throws {
        switch self {
        case .taskCompletion:
            break
        case .stageDelivery(let criteria, _):
            _ = try GoalCyclePolicy.validateSingleLine(criteria, field: "阶段交付条件", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        case .repeatCount(let target):
            guard GoalCyclePolicy.repeatTargetRange.contains(target) else {
                throw GoalCyclePolicy.ValidationError(field: "目标次数", message: "次数须为 \(GoalCyclePolicy.repeatTargetRange.lowerBound) 至 \(GoalCyclePolicy.repeatTargetRange.upperBound) 的正整数。")
            }
        }
    }
}

package enum GoalCommitmentStatus: String, Codable, CaseIterable, Sendable {
    case active
    case replaced
    case corrected
}

package struct GoalStageDeliveryEvidence: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let occurredAt: Date
    package let recordedAt: Date
    package let verdict: GoalVerdict
    package let summary: String
    package let documentKey: GoalDocumentRef?
    package let sourceOrigin: GoalSourceOrigin

    package init(
        id: UUID = UUID(),
        occurredAt: Date,
        recordedAt: Date = .now,
        verdict: GoalVerdict = .passed,
        summary: String,
        documentKey: GoalDocumentRef? = nil,
        sourceOrigin: GoalSourceOrigin = .local
    ) {
        self.id = id
        self.occurredAt = occurredAt
        self.recordedAt = recordedAt
        self.verdict = verdict
        self.summary = summary
        self.documentKey = documentKey
        self.sourceOrigin = sourceOrigin
    }

    package func validate() throws {
        try GoalCyclePolicy.validateDate(occurredAt, field: "交付时间")
        try GoalCyclePolicy.validateDate(recordedAt, field: "记录时间")
        _ = try GoalCyclePolicy.validateSingleLine(summary, field: "阶段交付说明", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
    }
}

/// Minimal persisted commitment record. Intentionally omits task title so
/// restricted tasks can never be disclosed from cached commitment text.
package struct GoalWeekCommitment: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let cycleID: UUID
    package let weekIndex: Int
    package let weekKey: String
    package let goalID: UUID
    package let goalVersion: Int
    package let taskID: UUID
    package let reviewIdentity: UUID
    package let origin: GoalSourceOrigin
    package var remoteID: String?
    package var repeatSeriesID: UUID?
    package var condition: GoalCommitmentCondition
    package let confirmedAt: Date
    package let effectiveStart: Date
    package let effectiveEnd: Date
    package let cycleTimeZoneID: String
    package var version: Int
    package var status: GoalCommitmentStatus
    package var adjustmentReason: String?
    package var replacedByCommitmentID: UUID?
    package var isExtraAddition: Bool
    package var stageDeliveries: [GoalStageDeliveryEvidence]

    package init(
        id: UUID = UUID(),
        cycleID: UUID,
        weekIndex: Int,
        weekKey: String,
        goalID: UUID,
        goalVersion: Int,
        taskID: UUID,
        reviewIdentity: UUID,
        origin: GoalSourceOrigin,
        remoteID: String? = nil,
        repeatSeriesID: UUID? = nil,
        condition: GoalCommitmentCondition = .taskCompletion,
        confirmedAt: Date,
        effectiveStart: Date,
        effectiveEnd: Date,
        cycleTimeZoneID: String,
        version: Int = 1,
        status: GoalCommitmentStatus = .active,
        adjustmentReason: String? = nil,
        replacedByCommitmentID: UUID? = nil,
        isExtraAddition: Bool = false,
        stageDeliveries: [GoalStageDeliveryEvidence] = []
    ) {
        self.id = id
        self.cycleID = cycleID
        self.weekIndex = weekIndex
        self.weekKey = weekKey
        self.goalID = goalID
        self.goalVersion = goalVersion
        self.taskID = taskID
        self.reviewIdentity = reviewIdentity
        self.origin = origin
        self.remoteID = remoteID
        self.repeatSeriesID = repeatSeriesID
        self.condition = condition
        self.confirmedAt = confirmedAt
        self.effectiveStart = effectiveStart
        self.effectiveEnd = effectiveEnd
        self.cycleTimeZoneID = cycleTimeZoneID
        self.version = version
        self.status = status
        self.adjustmentReason = adjustmentReason
        self.replacedByCommitmentID = replacedByCommitmentID
        self.isExtraAddition = isExtraAddition
        self.stageDeliveries = stageDeliveries
    }

    /// Active and mid-week replaced original commitments stay in the week's
    /// original denominator; extra mid-week additions are tracked separately.
    package var countsInDenominator: Bool {
        !isExtraAddition
    }

    package func validate(executionWeeks: Int) throws {
        guard (1...executionWeeks).contains(weekIndex) else {
            throw GoalCyclePolicy.ValidationError(field: "承诺周次", message: "周次超出执行周期。")
        }
        let zone = try GoalCyclePolicy.validateTimeZone(cycleTimeZoneID)
        _ = try GoalCycleCalendar.decodeMonday(weekKey, in: zone, field: "承诺周")
        try condition.validate()
        try GoalCyclePolicy.validateDate(confirmedAt, field: "确认时间")
        try GoalCyclePolicy.validateDate(effectiveStart, field: "起算时刻")
        try GoalCyclePolicy.validateDate(effectiveEnd, field: "截止时刻")
        guard effectiveEnd > effectiveStart, effectiveStart >= confirmedAt else {
            throw GoalCyclePolicy.ValidationError(field: "有效区间", message: "起算时刻须在确认后，且早于截止时刻。")
        }
        guard GoalCyclePolicy.revisionRange.contains(version), goalVersion >= 1 else {
            throw GoalCyclePolicy.ValidationError(field: "承诺版本", message: "版本号必须为正整数。")
        }
        guard stageDeliveries.count <= GoalCyclePolicy.maxStageDeliveriesPerCommitment else {
            throw GoalCyclePolicy.ValidationError(field: "阶段交付", message: "阶段交付记录超过上限。")
        }
        for delivery in stageDeliveries { try delivery.validate() }
        if let adjustmentReason {
            _ = try GoalCyclePolicy.validateSingleLine(adjustmentReason, field: "调整原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        }
    }
}

package enum GoalSettlementVerdict: String, Codable, CaseIterable, Sendable {
    case fulfilled
    case missed
    case unknown
    case restricted

    package var label: String {
        switch self {
        case .fulfilled: "已兑现"
        case .missed: "未兑现"
        case .unknown: "待核对"
        case .restricted: "受限"
        }
    }
}

package struct GoalCommitmentSettlementRecord: Identifiable, Codable, Equatable, Sendable {
    package var id: UUID { commitmentID }
    package let commitmentID: UUID
    package let goalID: UUID
    package let taskID: UUID
    package let reviewIdentity: UUID
    package let origin: GoalSourceOrigin
    package var remoteID: String?
    package var verdict: GoalSettlementVerdict
    package var occurredAt: Date?
    package var actualCount: Int?
    package var targetCount: Int?
    package var evidenceNote: String
    package var manualReason: String?

    package init(
        commitmentID: UUID,
        goalID: UUID,
        taskID: UUID,
        reviewIdentity: UUID,
        origin: GoalSourceOrigin,
        remoteID: String? = nil,
        verdict: GoalSettlementVerdict,
        occurredAt: Date? = nil,
        actualCount: Int? = nil,
        targetCount: Int? = nil,
        evidenceNote: String = "",
        manualReason: String? = nil
    ) {
        self.commitmentID = commitmentID
        self.goalID = goalID
        self.taskID = taskID
        self.reviewIdentity = reviewIdentity
        self.origin = origin
        self.remoteID = remoteID
        self.verdict = verdict
        self.occurredAt = occurredAt
        self.actualCount = actualCount
        self.targetCount = targetCount
        self.evidenceNote = evidenceNote
        self.manualReason = manualReason
    }
}

package struct GoalSettlementRevision: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let commitmentID: UUID
    package let version: Int
    package let revisedAt: Date
    package let previousVerdict: GoalSettlementVerdict
    package let newVerdict: GoalSettlementVerdict
    package let reason: String

    package init(
        id: UUID = UUID(),
        commitmentID: UUID,
        version: Int,
        revisedAt: Date,
        previousVerdict: GoalSettlementVerdict,
        newVerdict: GoalSettlementVerdict,
        reason: String
    ) {
        self.id = id
        self.commitmentID = commitmentID
        self.version = version
        self.revisedAt = revisedAt
        self.previousVerdict = previousVerdict
        self.newVerdict = newVerdict
        self.reason = reason
    }

    package func validate() throws {
        guard version >= 2 else {
            throw GoalCyclePolicy.ValidationError(field: "结算修订", message: "版本号无效。")
        }
        try GoalCyclePolicy.validateDate(revisedAt, field: "修订时间")
        _ = try GoalCyclePolicy.validateSingleLine(reason, field: "更正原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
    }
}

package enum GoalReviewAction: String, Codable, CaseIterable, Sendable {
    case `continue`
    case adjust
    case stop

    package var label: String {
        switch self {
        case .continue: "继续"
        case .adjust: "调整"
        case .stop: "停止"
        }
    }
}

package struct GoalReviewDecision: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let goalID: UUID?
    package var action: GoalReviewAction
    package var reason: String
    package let recordedAt: Date

    package init(
        id: UUID = UUID(),
        goalID: UUID? = nil,
        action: GoalReviewAction,
        reason: String,
        recordedAt: Date = .now
    ) {
        self.id = id
        self.goalID = goalID
        self.action = action
        self.reason = reason
        self.recordedAt = recordedAt
    }

    package func validate() throws {
        _ = try GoalCyclePolicy.validateSingleLine(reason, field: "复盘决定原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        try GoalCyclePolicy.validateDate(recordedAt, field: "决定时间")
    }
}

/// Independent persisted weekly settlement fact. Survives rolling 12-week
/// baseline eviction and deletion of standalone WeekSnapshots (C08 / D09).
package struct GoalWeekSettlement: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let cycleID: UUID
    package let weekIndex: Int
    package let weekKey: String
    package let settledAt: Date
    package let effectiveStart: Date
    package let effectiveEnd: Date
    package var version: Int
    package var records: [GoalCommitmentSettlementRecord]
    package var revisions: [GoalSettlementRevision]
    package var decisions: [GoalReviewDecision]
    package var clearedRemoteEvidence: Bool
    package var reviewNote: String

    package init(
        id: UUID = UUID(),
        cycleID: UUID,
        weekIndex: Int,
        weekKey: String,
        settledAt: Date,
        effectiveStart: Date,
        effectiveEnd: Date,
        version: Int = 1,
        records: [GoalCommitmentSettlementRecord],
        revisions: [GoalSettlementRevision] = [],
        decisions: [GoalReviewDecision] = [],
        clearedRemoteEvidence: Bool = false,
        reviewNote: String = ""
    ) {
        self.id = id
        self.cycleID = cycleID
        self.weekIndex = weekIndex
        self.weekKey = weekKey
        self.settledAt = settledAt
        self.effectiveStart = effectiveStart
        self.effectiveEnd = effectiveEnd
        self.version = version
        self.records = records
        self.revisions = revisions
        self.decisions = decisions
        self.clearedRemoteEvidence = clearedRemoteEvidence
        self.reviewNote = reviewNote
    }

    package var fulfilledCount: Int {
        records.filter { $0.verdict == .fulfilled }.count
    }

    package var totalCount: Int {
        records.count
    }

    package var hasUnknownOrRestricted: Bool {
        records.contains { $0.verdict == .unknown || $0.verdict == .restricted }
    }

    package func validate(executionWeeks: Int, zone: TimeZone) throws {
        guard (1...executionWeeks).contains(weekIndex) else {
            throw GoalCyclePolicy.ValidationError(field: "结算周次", message: "周次超出执行周期。")
        }
        _ = try GoalCycleCalendar.decodeMonday(weekKey, in: zone, field: "结算周")
        try GoalCyclePolicy.validateDate(settledAt, field: "结算时间")
        try GoalCyclePolicy.validateDate(effectiveStart, field: "起算时刻")
        try GoalCyclePolicy.validateDate(effectiveEnd, field: "截止时刻")
        guard effectiveStart < effectiveEnd, settledAt >= effectiveEnd else {
            throw GoalCyclePolicy.ValidationError(field: "结算时间", message: "只能在有效区间截止后结算。")
        }
        guard GoalCyclePolicy.revisionRange.contains(version),
              records.count <= GoalCyclePolicy.maxCommitmentsPerWeek,
              Set(records.map(\.commitmentID)).count == records.count,
              revisions.count <= GoalCyclePolicy.maxSettlementRevisionsPerWeek,
              decisions.count <= GoalCyclePolicy.maxDecisionsPerWeek else {
            throw GoalCyclePolicy.ValidationError(field: "周结算", message: "周结算记录重复或超出上限。")
        }
        let recordIDs = Set(records.map(\.commitmentID))
        for record in records {
            if let occurredAt = record.occurredAt {
                try GoalCyclePolicy.validateDate(occurredAt, field: "兑现时间")
            }
            _ = try GoalCyclePolicy.validateMultiLine(record.evidenceNote, field: "兑现依据", limit: GoalCyclePolicy.maxNote)
            if let reason = record.manualReason {
                _ = try GoalCyclePolicy.validateSingleLine(reason, field: "人工核验理由", limit: GoalCyclePolicy.maxShortText)
            }
            guard record.actualCount.map({ $0 >= 0 }) ?? true,
                  record.targetCount.map({ GoalCyclePolicy.repeatTargetRange.contains($0) }) ?? true else {
                throw GoalCyclePolicy.ValidationError(field: "兑现次数", message: "兑现次数或目标次数无效。")
            }
        }
        for rev in revisions {
            try rev.validate()
            guard recordIDs.contains(rev.commitmentID), rev.version <= version else {
                throw GoalCyclePolicy.ValidationError(field: "结算修订", message: "未找到对应的结算记录或版本。")
            }
        }
        for decision in decisions { try decision.validate() }
        _ = try GoalCyclePolicy.validateMultiLine(reviewNote, field: "周复盘文字", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
    }
}

package enum GoalReviewExportSection: String, Codable, CaseIterable, Identifiable, Sendable {
    case originalAndChanges
    case finalOutcomes
    case executionSummary
    case timeGaps
    case projectsAndMaterials
    case lessons
    case carryoverDecisions
    case nextFocus

    package var id: Self { self }

    package var label: String {
        switch self {
        case .originalAndChanges: "原始目标与变更"
        case .finalOutcomes: "最终成果"
        case .executionSummary: "执行记录"
        case .timeGaps: "时间差距"
        case .projectsAndMaterials: "项目与资料"
        case .lessons: "经验总结"
        case .carryoverDecisions: "遗留决定"
        case .nextFocus: "下一轮重点"
        }
    }

    package static let defaultSelected: [GoalReviewExportSection] = [
        .originalAndChanges, .finalOutcomes, .executionSummary, .lessons, .carryoverDecisions, .nextFocus
    ]
}

package enum GoalCarryoverDisposition: String, Codable, CaseIterable, Sendable {
    case keepInOriginalProject
    case unlinkFromGoal
    case carryIntoNextCycle

    package var label: String {
        switch self {
        case .keepInOriginalProject: "保留原任务"
        case .unlinkFromGoal: "解除目标关联"
        case .carryIntoNextCycle: "带入下期草稿"
        }
    }
}

package struct GoalCarryoverDecision: Identifiable, Codable, Equatable, Sendable {
    package let id: UUID
    package let goalID: UUID
    package let taskID: UUID?
    package var disposition: GoalCarryoverDisposition
    package var note: String

    package init(
        id: UUID = UUID(),
        goalID: UUID,
        taskID: UUID? = nil,
        disposition: GoalCarryoverDisposition,
        note: String = ""
    ) {
        self.id = id
        self.goalID = goalID
        self.taskID = taskID
        self.disposition = disposition
        self.note = note
    }
}

package struct GoalCycleReviewRecord: Identifiable, Codable, Equatable, Sendable {
    package var id: UUID { cycleID }
    package let cycleID: UUID
    package var version: Int
    package var updatedAt: Date
    package var archivedAt: Date?
    package var summaryText: String
    package var lessonsText: String
    package var nextFocusText: String
    package var carryoverDecisions: [GoalCarryoverDecision]
    package var selectedSections: [GoalReviewExportSection]
    package var includeTaskTitles: Bool
    package var includeMaterialReferences: Bool
    package var includePrivateMotivation: Bool
    package var exportedNoteKey: GoalDocumentRef?
    package var exportedNoteTitle: String?

    package init(
        cycleID: UUID,
        version: Int = 1,
        updatedAt: Date = .now,
        archivedAt: Date? = nil,
        summaryText: String = "",
        lessonsText: String = "",
        nextFocusText: String = "",
        carryoverDecisions: [GoalCarryoverDecision] = [],
        selectedSections: [GoalReviewExportSection] = GoalReviewExportSection.defaultSelected,
        includeTaskTitles: Bool = false,
        includeMaterialReferences: Bool = false,
        includePrivateMotivation: Bool = false,
        exportedNoteKey: GoalDocumentRef? = nil,
        exportedNoteTitle: String? = nil
    ) {
        self.cycleID = cycleID
        self.version = version
        self.updatedAt = updatedAt
        self.archivedAt = archivedAt
        self.summaryText = summaryText
        self.lessonsText = lessonsText
        self.nextFocusText = nextFocusText
        self.carryoverDecisions = carryoverDecisions
        self.selectedSections = selectedSections
        self.includeTaskTitles = includeTaskTitles
        self.includeMaterialReferences = includeMaterialReferences
        self.includePrivateMotivation = includePrivateMotivation
        self.exportedNoteKey = exportedNoteKey
        self.exportedNoteTitle = exportedNoteTitle
    }

    package func validate() throws {
        guard GoalCyclePolicy.revisionRange.contains(version), carryoverDecisions.count <= GoalCyclePolicy.maxCarryoverDecisions else {
            throw GoalCyclePolicy.ValidationError(field: "周期复盘", message: "复盘版本或遗留决定超出上限。")
        }
        try GoalCyclePolicy.validateDate(updatedAt, field: "复盘更新时间")
        if let archivedAt { try GoalCyclePolicy.validateDate(archivedAt, field: "归档时间") }
        _ = try GoalCyclePolicy.validateMultiLine(summaryText, field: "复盘摘要", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(lessonsText, field: "经验总结", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        _ = try GoalCyclePolicy.validateMultiLine(nextFocusText, field: "下期重点", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        if let exportedNoteTitle {
            _ = try GoalCyclePolicy.validateSingleLine(exportedNoteTitle, field: "复盘笔记标题", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
        }
    }
}

// MARK: - Root Archive Container

package struct GoalArchiveDocument: Codable, Equatable, Sendable {
    package var schema: Int
    package var revisionID: UUID
    package var lastOperationID: UUID?
    package var cycles: [GoalCycle]
    package var goals: [GoalItem]
    package var observations: [GoalObservation]
    package var links: [GoalTaskLink]
    package var commitments: [GoalWeekCommitment]
    package var settlements: [GoalWeekSettlement]
    package var reviews: [GoalCycleReviewRecord]

    package init(
        schema: Int = GoalCyclePolicy.schema,
        revisionID: UUID = UUID(),
        lastOperationID: UUID? = nil,
        cycles: [GoalCycle] = [],
        goals: [GoalItem] = [],
        observations: [GoalObservation] = [],
        links: [GoalTaskLink] = [],
        commitments: [GoalWeekCommitment] = [],
        settlements: [GoalWeekSettlement] = [],
        reviews: [GoalCycleReviewRecord] = []
    ) {
        self.schema = schema
        self.revisionID = revisionID
        self.lastOperationID = lastOperationID
        self.cycles = cycles
        self.goals = goals
        self.observations = observations
        self.links = links
        self.commitments = commitments
        self.settlements = settlements
        self.reviews = reviews
    }

    package func validate() throws {
        guard schema == GoalCyclePolicy.schema else {
            throw schema > GoalCyclePolicy.schema ? GoalCyclePolicy.unsupportedSchema : GoalCyclePolicy.archiveUnavailable
        }
        guard cycles.count <= GoalCyclePolicy.maxCycles else {
            throw GoalCyclePolicy.ValidationError(field: "周期列表", message: "周期数量超过上限（\(GoalCyclePolicy.maxCycles)）。")
        }
        var cyclesByID = [UUID: GoalCycle]()
        cyclesByID.reserveCapacity(cycles.count)
        for cycle in cycles {
            try cycle.validate()
            guard cyclesByID.updateValue(cycle, forKey: cycle.id) == nil else {
                throw GoalCyclePolicy.ValidationError(field: "周期标识", message: "存在重复的周期标识。")
            }
        }
        // Single active primary cycle rule: active/scheduled cycles cannot overlap.
        let occupying = cycles.filter { $0.status.occupiesPrimarySlot }
        for i in occupying.indices {
            for j in occupying.indices where j > i {
                if try GoalCycleCalendar.executionIntervalsOverlap(occupying[i], occupying[j]) {
                    throw GoalCyclePolicy.activeOverlap
                }
            }
        }

        var goalsByCycle = [UUID: Int]()
        var goalsByID = [UUID: GoalItem]()
        for goal in goals {
            guard let cycle = cyclesByID[goal.cycleID] else {
                throw GoalCyclePolicy.ValidationError(field: "目标归属", message: "目标引用了不存在的周期。")
            }
            goalsByCycle[goal.cycleID, default: 0] += 1
            guard goalsByCycle[goal.cycleID, default: 0] <= GoalCyclePolicy.maxGoalsPerCycle else {
                throw GoalCyclePolicy.ValidationError(field: "目标列表", message: "单周期目标数量超过上限（\(GoalCyclePolicy.maxGoalsPerCycle)）。")
            }
            try goal.validate(executionWeeks: cycle.executionWeeks)
            guard goalsByID.updateValue(goal, forKey: goal.id) == nil else {
                throw GoalCyclePolicy.ValidationError(field: "目标标识", message: "存在重复的目标标识。")
            }
        }

        // Active / scheduled cycles must contain at least one goal.
        for cycle in cycles where cycle.status == .active || cycle.status == .scheduled {
            guard goalsByCycle[cycle.id, default: 0] >= 1 else {
                throw GoalCyclePolicy.requiresValidGoal
            }
        }

        var obsByGoal = [UUID: Int]()
        var obsIDs = Set<UUID>()
        for obs in observations {
            guard obsIDs.insert(obs.id).inserted,
                  let goal = goalsByID[obs.goalID],
                  goal.cycleID == obs.cycleID else {
                throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "观测记录引用无效或标识重复。")
            }
            obsByGoal[obs.goalID, default: 0] += 1
            guard obsByGoal[obs.goalID, default: 0] <= GoalCyclePolicy.maxObservationsPerGoal else {
                throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "单目标观测记录超过上限（\(GoalCyclePolicy.maxObservationsPerGoal)）。")
            }
            guard let metric = goal.metric(for: obs),
                  obs.milestoneID.map({ id in goal.milestones.contains { $0.id == id } }) ?? true else {
                throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "指标或里程碑与发生时的目标版本不匹配。")
            }
            try obs.validate(metric: metric)
        }

        var linksByCycle = [UUID: Int]()
        var linkIDs = Set<UUID>()
        // Track at most one active primary goal per (cycle, reviewIdentity, origin).
        var primaryTaskOwners = Set<String>()
        for link in links {
            guard linkIDs.insert(link.id).inserted,
                  let cycle = cyclesByID[link.cycleID],
                  let goal = goalsByID[link.goalID],
                  goal.cycleID == link.cycleID else {
                throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "任务关联引用无效或标识重复。")
            }
            linksByCycle[link.cycleID, default: 0] += 1
            guard linksByCycle[link.cycleID, default: 0] <= GoalCyclePolicy.maxLinksPerCycle else {
                throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "单周期关联数量超过上限（\(GoalCyclePolicy.maxLinksPerCycle)）。")
            }
            if let milestoneID = link.milestoneID, !goal.milestones.contains(where: { $0.id == milestoneID }) {
                throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "关联的里程碑不存在。")
            }
            try link.validate(executionWeeks: cycle.executionWeeks)
            if link.isActive && link.isPrimaryGoal {
                let ownerKey = "\(link.cycleID.uuidString):\(link.origin.rawValue):\(link.reviewIdentity.uuidString)"
                guard primaryTaskOwners.insert(ownerKey).inserted else {
                    throw GoalCyclePolicy.ValidationError(field: "主要归属", message: "同一任务在同一周期内只能有一个主要目标归属。")
                }
            }
        }

        var commitCountByWeek = [String: Int]()
        var commitsByID = [UUID: GoalWeekCommitment]()
        var windowsByCycle = [UUID: [GoalWeekWindow]]()
        func executionWeek(_ index: Int, for cycle: GoalCycle) throws -> GoalWeekWindow {
            if windowsByCycle[cycle.id] == nil {
                windowsByCycle[cycle.id] = try GoalCycleCalendar.windows(for: cycle)
            }
            guard let weeks = windowsByCycle[cycle.id], index > 0, index <= cycle.executionWeeks, index <= weeks.count else {
                throw GoalCyclePolicy.ValidationError(field: "执行周", message: "承诺或结算超出周期范围。")
            }
            return weeks[index - 1]
        }
        var activeInstancePerWeek = Set<String>()
        for commit in commitments {
            guard commitsByID.updateValue(commit, forKey: commit.id) == nil,
                  let cycle = cyclesByID[commit.cycleID],
                  let goal = goalsByID[commit.goalID],
                  goal.cycleID == commit.cycleID else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "周承诺引用无效或标识重复。")
            }
            try commit.validate(executionWeeks: cycle.executionWeeks)
            let window = try executionWeek(commit.weekIndex, for: cycle)
            guard commit.weekKey == window.weekKey, commit.cycleTimeZoneID == cycle.timeZoneID,
                  commit.effectiveStart >= window.start, commit.effectiveEnd <= window.endExclusive,
                  commit.goalVersion <= goal.version else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "执行周、时区或目标版本与承诺不匹配。")
            }
            let weekBucket = "\(commit.cycleID.uuidString):\(commit.weekIndex)"
            commitCountByWeek[weekBucket, default: 0] += 1
            guard commitCountByWeek[weekBucket, default: 0] <= GoalCyclePolicy.maxCommitmentsPerWeek else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "单周承诺数超过上限（\(GoalCyclePolicy.maxCommitmentsPerWeek)）。")
            }
            if commit.countsInDenominator {
                let instKey = "\(weekBucket):\(commit.origin.rawValue):\(commit.reviewIdentity.uuidString)"
                guard activeInstancePerWeek.insert(instKey).inserted else {
                    throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "同一周内同一执行实例不能重复承诺。")
                }
            }
        }

        var settlementsByCycle = [UUID: Int]()
        var settlementKeys = Set<String>()
        for settlement in settlements {
            guard let cycle = cyclesByID[settlement.cycleID] else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "周结算引用了不存在的周期。")
            }
            settlementsByCycle[settlement.cycleID, default: 0] += 1
            guard settlementsByCycle[settlement.cycleID, default: 0] <= GoalCyclePolicy.maxSettlementsPerCycle else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "单周期结算记录超过上限。")
            }
            let zone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
            try settlement.validate(executionWeeks: cycle.executionWeeks, zone: zone)
            let window = try executionWeek(settlement.weekIndex, for: cycle)
            let cutoff = min(window.endExclusive, cycle.endedEarlyAt ?? window.endExclusive)
            guard settlement.weekKey == window.weekKey, settlement.effectiveStart >= window.start,
                  settlement.effectiveEnd == cutoff else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "结算时间与执行周或周期截止不匹配。")
            }
            for record in settlement.records {
                guard let commitment = commitsByID[record.commitmentID], commitment.countsInDenominator,
                      commitment.cycleID == settlement.cycleID, commitment.weekIndex == settlement.weekIndex,
                      commitment.goalID == record.goalID, commitment.taskID == record.taskID,
                      commitment.reviewIdentity == record.reviewIdentity, commitment.origin == record.origin,
                      commitment.remoteID == record.remoteID else {
                    throw GoalCyclePolicy.ValidationError(field: "周结算", message: "结算记录找不到匹配的原周承诺。")
                }
            }
            for decision in settlement.decisions {
                if let id = decision.goalID, goalsByID[id]?.cycleID != settlement.cycleID {
                    throw GoalCyclePolicy.ValidationError(field: "复盘决定", message: "目标不属于本结算周期。")
                }
            }
            let skey = "\(settlement.cycleID.uuidString):\(settlement.weekIndex)"
            guard settlementKeys.insert(skey).inserted else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "同一周期第 \(settlement.weekIndex) 周存在重复结算。")
            }
        }

        var reviewIDs = Set<UUID>()
        for review in reviews {
            guard reviewIDs.insert(review.cycleID).inserted,
                  cyclesByID[review.cycleID] != nil else {
                throw GoalCyclePolicy.ValidationError(field: "周期复盘", message: "周期复盘引用无效或重复。")
            }
            try review.validate()
        }
    }
}
