import Foundation
import IsleCore

/// Centralized configuration, limits, template defaults, and field-level
/// validation errors for native goal management. Business constants live here
/// rather than scattered across views, calculations, or test fixtures.
package enum GoalCyclePolicy {
    // MARK: - Archive & Format Limits
    package static let file = "goals.json"
    package static let upgradeBackupFile = "goals-before-upgrade.json"
    package static let schema = 1
    package static let maxArchiveBytes = 24 * Policy.mebibyte
    package static let maxTimeZoneBytes = 128

    // MARK: - Collection Caps (explicit bounds preventing unbounded growth)
    package static let maxCycles = 128
    package static let maxGoalsPerCycle = 64
    package static let maxSupplementalMetrics = 16
    package static let maxMilestonesPerGoal = 64
    package static let maxRevisionsPerGoal = 128
    package static let maxObservationsPerGoal = 4_096
    // Keep a full goal's worth of counts representable even when all land in one week.
    package static let maxObservationCount = Int.max / maxObservationsPerGoal
    package static let maxCorrectionsPerObservation = 64
    // Double preserves every integer through this magnitude. Above it an
    // increment of one may silently change the recorded outcome.
    package static let numericMagnitudeLimit = Double(Int(1) << (Double.significandBitCount + 1))
    package static let percentScale = 100.0
    package static let tenths = 10.0
    package static let hundredths = 100.0
    package static let revisionRange = 1..<Int.max
    package static let maxLinksPerCycle = 4_096
    package static let maxMaterialsPerGoal = 64
    package static let maxLinkedProjectsPerGoal = 64
    package static let maxCommitmentsPerWeek = 64
    package static let maxStageDeliveriesPerCommitment = 32
    package static let maxSettlementsPerCycle = 256
    package static let maxSettlementRevisionsPerWeek = 128
    package static let maxDecisionsPerWeek = 64
    package static let maxCarryoverDecisions = 128
    package static let maxOutlineItems = 100

    // MARK: - Template Defaults & Ranges
    package static let defaultExecutionWeeks = 12
    package static let defaultReviewWeeks = 1
    package static let executionWeeksRange = 1...104
    package static let reviewWeeksRange = 0...4
    package static let recommendedCoreGoalsRange = 1...3
    package static let defaultCheckpointWeeks = [4, 8]
    package static let optionalExecutionReferencePercent: Double = 85.0
    package static let weeklyBudgetMinutesRange = 1...(24 * 60 * 7)
    package static let repeatTargetRange = 1...365
    package static let countTargetRange = 1...100_000
    package static let habitWeeklyTargetRange = 1...100

    // MARK: - Text Length Limits (aligned with Policy / PlanPolicy)
    package static let maxTitle = Policy.PlanSource.maxTitle
    package static let maxTheme = 200
    package static let maxDomain = 80
    package static let maxUnit = 32
    package static let maxShortText = 256
    package static let maxNote = 4_096
    package static let maxDeliverableKey = 160
    package static let maxRemoteID = 256
    package static let maxOriginID = 256

    // MARK: - Character Validation
    package static let singleLineInvalid = CharacterSet.controlCharacters.union(.newlines)
    package static let multiLineInvalid = CharacterSet.controlCharacters.subtracting(.init(charactersIn: "\t\r\n"))

    // MARK: - Shared Problem Messages
    package static let archiveUnavailable = Problem("本机目标归档不可用或已损坏，原文件已保留，普通计划与手写复盘仍可正常使用。")
    package static let archiveStale = Problem("目标记录已变化，请刷新后再保存。")
    package static let archiveBusy = Problem("本机目标归档正忙，请稍后重试。")
    package static let backupFailed = Problem("无法生成或校验升级前备份，已停止升级并保留原目标档案。")
    package static let activeOverlap = Problem("同一份本机计划同时只能有一个执行期重叠的主周期。请存为草稿、调整起始周或先提前结束当前周期。")
    package static let requiresValidGoal = Problem("启用周期前至少需要一个有效目标及其验收条件。")
    package static let unsupportedSchema = Problem("目标归档来自更高版本，当前版本拒绝读取以保护原文件。")
    package static let cannotModifyArchived = Problem("已归档周期不能直接改写原记录，请使用追加修订。")
    package static let restrictedSummaryNotice = "权限已收缩或部分资料不可见，无法完整核对。"
    package static let uncommittedMark = "—"
    package static let unrecordedMark = "未记录"

    // MARK: - Field-Level Validation Error
    package struct ValidationError: LocalizedError, Equatable, Sendable {
        package let field: String
        package let message: String

        package init(field: String, message: String) {
            self.field = field
            self.message = message
        }

        package var errorDescription: String? { "\(field)：\(message)" }
    }

    // MARK: - Text Helpers
    package static func validateSingleLine(
        _ raw: String,
        field: String,
        limit: Int,
        allowEmpty: Bool = false
    ) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.rangeOfCharacter(from: singleLineInvalid) == nil else {
            throw ValidationError(field: field, message: "须为单行文字，不能包含换行或控制字符。")
        }
        guard allowEmpty || !trimmed.isEmpty else {
            throw ValidationError(field: field, message: "不能为空。")
        }
        guard trimmed.count <= limit,
              trimmed.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size else {
            throw ValidationError(field: field, message: "最多 \(limit) 个字符，禁止静默截断。")
        }
        return trimmed
    }

    package static func validateMultiLine(
        _ raw: String,
        field: String,
        limit: Int,
        allowEmpty: Bool = true
    ) throws -> String {
        guard raw.rangeOfCharacter(from: multiLineInvalid) == nil else {
            throw ValidationError(field: field, message: "包含非法控制字符。")
        }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowEmpty || !clean.isEmpty else {
            throw ValidationError(field: field, message: "不能为空。")
        }
        guard raw.count <= limit,
              raw.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size else {
            throw ValidationError(field: field, message: "最多 \(limit) 个字符，禁止静默截断。")
        }
        return raw
    }

    package static func validateFinite(_ value: Double, field: String) throws {
        guard value.isFinite else {
            throw ValidationError(field: field, message: "必须为有限数值。")
        }
    }

    package static func validateMetricNumber(_ value: Double, field: String) throws {
        try validateFinite(value, field: field)
        guard abs(value) <= numericMagnitudeLimit else {
            throw ValidationError(field: field, message: "超出可准确记录的数值范围，请调整单位。")
        }
    }

    package static func progress(value: Double, from start: Double, to target: Double) throws -> Double {
        let difference = target - start
        guard difference.isFinite, difference != 0 else {
            throw ValidationError(field: "目标值", message: "起始值和目标值须形成有效差值。")
        }
        let ratio = (value - start) / difference
        guard ratio.isFinite, abs(ratio) <= Double(Int.max) / percentScale else {
            throw ValidationError(field: "观测值", message: "百分比超出支持范围，请核对数值或单位。")
        }
        return ratio
    }

    package static func validateDate(_ date: Date, field: String) throws {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw ValidationError(field: field, message: "日期无效。")
        }
        do {
            try PlanningCalendar.validateDate(date)
        } catch {
            throw ValidationError(field: field, message: "日期超出支持范围（\(Policy.PlanSource.years.lowerBound)-\(Policy.PlanSource.years.upperBound)）。")
        }
    }

    package static func validateTimeZone(_ identifier: String, field: String = "周期时区") throws -> TimeZone {
        guard !identifier.isEmpty,
              identifier.utf8.count <= maxTimeZoneBytes,
              identifier.rangeOfCharacter(from: singleLineInvalid) == nil,
              let zone = TimeZone(identifier: identifier) else {
            throw ValidationError(field: field, message: "时区标识无效。")
        }
        return zone
    }
}

/// Centralized percentage and numeric formatting used consistently across
/// models, views, exports, and tests.
package enum GoalMetricFormat {
    /// Uses unrounded ratio for threshold decisions; displays 1 decimal place,
    /// omitting trailing `.0` for exact integers (e.g. `50%`, `66.7%`, `84.4%`, `100%`).
    package static func percent(ratio: Double) -> String {
        guard ratio.isFinite else { return GoalCyclePolicy.uncommittedMark }
        let tenths = GoalCyclePolicy.tenths
        let scaled = (ratio * (GoalCyclePolicy.percentScale * tenths)).rounded() / tenths
        guard scaled.isFinite else { return GoalCyclePolicy.uncommittedMark }
        if let integer = Int(exactly: scaled) {
            return "\(integer)%"
        }
        if abs(scaled) > GoalCyclePolicy.numericMagnitudeLimit { return "\(scaled)%" }
        return String(format: "%.1f%%", scaled)
    }

    package static func clampedProgress(ratio: Double) -> Double {
        guard ratio.isFinite else { return 0 }
        return min(1.0, max(0.0, ratio))
    }

    package static func number(_ value: Double) -> String {
        guard value.isFinite else { return GoalCyclePolicy.unrecordedMark }
        if let integer = Int(exactly: value) { return String(integer) }
        guard abs(value) <= GoalCyclePolicy.numericMagnitudeLimit else { return String(value) }
        let scale = GoalCyclePolicy.hundredths
        let rounded = (value * scale).rounded() / scale
        if let integer = Int(exactly: rounded) { return String(integer) }
        if Int(exactly: rounded * GoalCyclePolicy.tenths) != nil {
            return String(format: "%.1f", rounded)
        }
        return String(format: "%.2f", rounded)
    }
}
