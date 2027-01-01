import Foundation
import IsleCore

// MARK: - Metric Evaluation Outputs

package enum GoalMetricStatus: Equatable, Sendable {
    /// No valid in-cycle observation has been recorded yet. Distinct from an actual zero.
    case unrecorded
    /// Quantitative or milestone progress with real value and clamped progress bar.
    case measured(progressRatio: Double, met: Bool)
    /// Habit metric evaluated for the current week and across eligible weeks.
    case habit(weekCount: Int, weekTarget: Int, weekMet: Bool, metWeeks: Int, eligibleWeeks: Int)
    /// Qualitative manual verification. Never fabricates a percentage.
    case manual(GoalVerdict)

    package var isMet: Bool {
        switch self {
        case .unrecorded: false
        case .measured(_, let met): met
        case .habit(_, _, _, let metWeeks, let eligibleWeeks):
            eligibleWeeks > 0 && metWeeks >= eligibleWeeks
        case .manual(let verdict): verdict == .passed
        }
    }
}

package struct GoalMetricEvaluation: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let metricName: String
    package let kind: GoalMetricKind
    package let unit: String
    package let required: Bool
    package let status: GoalMetricStatus
    /// Human-readable primary readout (e.g. `5/6`, `50%`, `66.7%`, `2/3`, `未记录`, `待验证`, `0`).
    package let primaryDisplay: String
    /// Secondary detail showing actual unrounded/overshoot/regressed values or week status.
    package let detailDisplay: String
    /// Progress bar value strictly clamped to `0...1`; `nil` for manual or unrecorded.
    package let clampedBarFraction: Double?
    /// True when the latest reading is older than a scheduled check point or missing for a due check week.
    package let isStale: Bool
    /// Number of pending-verification items waiting for evidence/review.
    package let pendingVerificationCount: Int
    package let latestObservationAt: Date?
    package let rawRatio: Double?
    package let rawValue: Double?
    package let passedCount: Int?
    package let totalCount: Int?
}

package struct GoalMetricSegment: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let version: Int
    package let unit: String
    package let periodLabel: String
    package let summary: String
    package let evaluation: GoalMetricEvaluation
}

package struct GoalStageExpectation: Equatable, Sendable {
    package let milestone: GoalMilestone
    package let isDueThisWeek: Bool
    package let isPastDue: Bool
    package let gapDescription: String?
}

package struct GoalEvaluation: Equatable, Sendable {
    package let goalID: UUID
    package let primary: GoalMetricEvaluation
    package let supplementals: [GoalMetricEvaluation]
    /// Present when the goal's primary metric was adjusted, showing progress
    /// against the original target alongside the adjusted target (C06).
    package let originalPrimary: GoalMetricEvaluation?
    /// Present when an adjustment changed to an incompatible unit/kind.
    package let incompatibleSegments: [GoalMetricSegment]
    package let allRequiredMet: Bool
    package let nextStageExpectation: GoalStageExpectation?
    package let pendingDeliverableCount: Int
    package let outsideCycleObservationCount: Int
}

// MARK: - Pure Metric Calculation Engine (Section 05)

package enum GoalMetricEngine {

    /// Deduplicates and validates a new observation before appending or updating
    /// an existing deliverable by `deliverableKey`.
    package static func prepareObservation(
        _ candidate: GoalObservation,
        for goal: GoalItem,
        metric: GoalMetric,
        cycle: GoalCycle,
        existing: [GoalObservation],
        now: Date
    ) throws -> (updatedList: [GoalObservation], deduplicated: Bool, saved: GoalObservation) {
        guard goal.cycleID == cycle.id, candidate.goalID == goal.id, candidate.cycleID == cycle.id,
              candidate.metricID == metric.id, candidate.version == 1, candidate.corrections.isEmpty else {
            throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "目标、指标或初始版本不匹配。")
        }
        try metric.validate(executionWeeks: cycle.executionWeeks)
        try candidate.validate(now: now, metric: metric)
        let bounds = try GoalCycleCalendar.executionBounds(for: cycle)
        let effectiveEnd = cycle.endedEarlyAt.map { min($0, bounds.endExclusive) } ?? bounds.endExclusive
        var normalized = candidate
        normalized.primaryMetricVersion = metric.id == goal.primaryMetric.id
            ? goal.primaryVersion(at: candidate.effectiveAt) : nil
        guard let versionedMetric = goal.metric(for: normalized), areUnitsCompatible(versionedMetric, metric) else {
            throw GoalCyclePolicy.ValidationError(field: "观测日期", message: "发生日期对应的指标口径已变更，请按当时的口径填写。")
        }
        if metric.kind == .count {
            normalized.deliverableKey = try GoalCyclePolicy.validateSingleLine(
                candidate.deliverableKey ?? "", field: "成果标识", limit: GoalCyclePolicy.maxDeliverableKey
            )
        }
        if metric.kind == .milestone {
            guard let id = normalized.milestoneID, goal.milestones.contains(where: { $0.id == id }) else {
                throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "请选择本目标的里程碑。")
            }
        }
        normalized.isOutsideCycle = normalized.effectiveAt < bounds.start || normalized.effectiveAt >= effectiveEnd

        // Evidence gate: if metric requires evidence and observation lacks it, keep as pendingVerification.
        if metric.requiresEvidence && normalized.verdict == .passed && !normalized.hasEvidence {
            normalized.verdict = .pendingVerification
        }

        if let prior = existing.first(where: { $0.id == normalized.id }) {
            guard prior == normalized else {
                throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "记录标识已使用，请使用更正操作。")
            }
            return (existing, true, prior)
        }

        // Changes to a compatible target retain the same deliverable identity.
        // A unit change starts a separate series even when the metric UUID is reused.
        func seriesStart(_ observation: GoalObservation) -> Int {
            let version = observation.primaryMetricVersion ?? goal.primaryVersion(at: observation.effectiveAt)
            return goal.revisions.last { $0.unitIncompatible && $0.version <= version }?.version ?? 1
        }
        let firstVersion = seriesStart(normalized)
        func sameSeries(_ observation: GoalObservation) -> Bool {
            guard observation.goalID == goal.id, observation.cycleID == cycle.id else { return false }
            if normalized.primaryMetricVersion == nil { return observation.metricID == metric.id }
            return goal.metric(for: observation) != nil &&
                !goal.supplementalMetrics.contains(where: { $0.id == observation.metricID }) &&
                seriesStart(observation) == firstVersion
        }

        // Same-timestamp conflict check for numeric snapshots on the same metric.
        if metric.kind == .increase || metric.kind == .decrease {
            if let conflict = existing.first(where: {
                sameSeries($0) &&
                $0.verdict != .revoked &&
                $0.effectiveAt == normalized.effectiveAt
            }) {
                throw GoalCyclePolicy.ValidationError(
                    field: "发生日期",
                    message: "同一时点已有观测记录（\(GoalMetricFormat.number(conflict.value ?? 0))），请使用明确更正而非重复写入。"
                )
            }
        }

        // Deliverable deduplication & re-verification reuse of original identity (A06).
        if metric.kind == .count, let key = normalized.deliverableKey {
            if let idx = existing.firstIndex(where: {
                sameSeries($0) && $0.deliverableKey?.clean == key
            }) {
                let prior = existing[idx]
                // Duplicate submission with identical verdict/value/evidence is idempotent (no double-count).
                if prior.verdict == normalized.verdict &&
                   prior.value == normalized.value &&
                   prior.evidenceDocumentKey == normalized.evidenceDocumentKey &&
                   prior.evidenceSummary == normalized.evidenceSummary {
                    return (existing, true, prior)
                }
                // Re-verification reuses the original deliverable observation ID and appends a correction record.
                guard prior.corrections.count < GoalCyclePolicy.maxCorrectionsPerObservation,
                      GoalCyclePolicy.revisionRange.contains(prior.version) else {
                    throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "更正次数已达上限。")
                }
                var next = prior
                let nextVersion = prior.version + 1
                let correction = GoalObservationCorrection(
                    correctedAt: now,
                    reason: normalized.note.clean.isEmpty ? "复验更新状态" : normalized.note.clean,
                    previousValue: prior.value,
                    newValue: normalized.value,
                    previousCount: prior.count,
                    newCount: normalized.count,
                    previousVerdict: prior.verdict,
                    newVerdict: normalized.verdict,
                    version: nextVersion
                )
                next.verdict = normalized.verdict
                // A re-verification changes the verdict, not the delivery date.
                // The correction records the separate confirmation time.
                next.note = normalized.note
                next.evidenceSummary = normalized.evidenceSummary
                next.evidenceDocumentKey = normalized.evidenceDocumentKey ?? prior.evidenceDocumentKey
                next.version = nextVersion
                next.corrections.append(correction)
                try next.validate(now: now, metric: metric)
                var list = existing
                list[idx] = next
                return (list, false, next)
            }
        }

        guard existing.lazy.filter({ $0.goalID == goal.id }).count < GoalCyclePolicy.maxObservationsPerGoal else {
            throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "单个目标的观测记录已达上限。")
        }
        var list = existing
        list.append(normalized)
        return (list, false, normalized)
    }

    /// Explicitly revokes or corrects an existing observation, keeping prior
    /// values, timestamp, reason, and monotonically increasing version (A06).
    package static func correctObservation(
        id: UUID,
        in existing: [GoalObservation],
        newVerdict: GoalVerdict,
        newValue: Double? = nil,
        newCount: Int? = nil,
        reason: String,
        at now: Date,
        metric: GoalMetric
    ) throws -> (updatedList: [GoalObservation], saved: GoalObservation) {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "更正原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        guard let idx = existing.firstIndex(where: { $0.id == id }) else {
            throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "未找到要更正的成果或观测记录。")
        }
        let prior = existing[idx]
        guard prior.metricID == metric.id else {
            throw GoalCyclePolicy.ValidationError(field: "指标", message: "原始记录与更正指标不匹配。")
        }
        guard GoalCyclePolicy.revisionRange.contains(prior.version),
              prior.corrections.count < GoalCyclePolicy.maxCorrectionsPerObservation else {
            throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "单条记录的更正次数已达上限。")
        }
        if let newValue { try GoalCyclePolicy.validateFinite(newValue, field: "新值") }
        if let newCount, newCount < 0 {
            throw GoalCyclePolicy.ValidationError(field: "新次数", message: "次数不能为负数。")
        }
        let confirmedVerdict: GoalVerdict = metric.requiresEvidence && newVerdict == .passed && !prior.hasEvidence
            ? .pendingVerification : newVerdict
        var next = prior
        let nextVersion = prior.version + 1
        let correction = GoalObservationCorrection(
            correctedAt: now,
            reason: cleanReason,
            previousValue: prior.value,
            newValue: newValue ?? prior.value,
            previousCount: prior.count,
            newCount: newCount ?? prior.count,
            previousVerdict: prior.verdict,
            newVerdict: confirmedVerdict,
            version: nextVersion
        )
        next.verdict = confirmedVerdict
        if let newValue { next.value = newValue }
        if let newCount { next.count = newCount }
        next.version = nextVersion
        next.corrections.append(correction)
        try next.validate(now: now, metric: metric)
        var list = existing
        list[idx] = next
        return (list, next)
    }

    /// Evaluates a goal's primary metric, supplemental metrics, original-target
    /// comparison (after target adjustment), unit-incompatible segments, and stage expectation.
    package static func evaluate(
        goal: GoalItem,
        observations: [GoalObservation],
        cycle: GoalCycle,
        currentWeekIndex: Int?,
        now: Date
    ) throws -> GoalEvaluation {
        let frame = try Frame(cycle: cycle, currentWeekIndex: currentWeekIndex, now: now)
        try goal.validate(executionWeeks: cycle.executionWeeks)
        // Materialize just the primary definition effective at this week's
        // exclusive cutoff. Never apply a later target to an earlier review.
        var goal = goal
        if let later = goal.revisions.firstIndex(where: { !frame.withinLimit($0.changedAt) }) {
            let next = goal.revisions[later]
            goal.primaryMetric = next.previousMetric
            goal.acceptanceCriteria = next.previousAcceptanceCriteria
            goal.version = next.version - 1
            goal.revisions.removeSubrange(later...)
        }
        goal.milestones = frame.milestones(goal.milestones, for: goal.primaryMetric)
        let all = observations.filter { $0.goalID == goal.id && $0.cycleID == cycle.id }
        let outsideCount = all.filter { $0.isOutsideCycle || $0.effectiveAt < frame.start || $0.effectiveAt >= frame.executionEnd }.count
        let goalObs = all.filter { frame.includes($0) }
        let supplementalIDs = Set(goal.supplementalMetrics.map(\.id))
        let primaryObs = goalObs.filter { !supplementalIDs.contains($0.metricID) && goal.metric(for: $0) != nil }
        let transitions = goal.revisions.filter(\.unitIncompatible)
        let firstCurrentVersion = transitions.last?.version ?? 1
        let currentSeries = primaryObs.filter {
            ($0.primaryMetricVersion ?? goal.primaryVersion(at: $0.effectiveAt)) >= firstCurrentVersion
        }
        let primaryEval = try evaluateMetric(
            goal.primaryMetric, milestones: goal.milestones, observations: currentSeries,
            frame: frame.series(from: transitions.last?.changedAt)
        )

        let supplementalEvals = try goal.supplementalMetrics.map { metric in
            try evaluateMetric(
                metric, milestones: goal.milestones,
                observations: goalObs.filter { $0.metricID == metric.id }, frame: frame
            )
        }

        var originalPrimaryEval: GoalMetricEvaluation?
        var segments = [GoalMetricSegment]()
        if !transitions.isEmpty {
            var lowerVersion = 1
            var lowerDate: Date?
            for revision in transitions {
                let segment = primaryObs.filter { observation in
                    let version = observation.primaryMetricVersion ?? goal.primaryVersion(at: observation.effectiveAt)
                    return version >= lowerVersion && version < revision.version
                }
                let prior = try evaluateMetric(
                    revision.previousMetric, milestones: goal.milestones, observations: segment,
                    frame: frame.series(from: lowerDate, until: revision.changedAt)
                )
                let version = revision.version - 1
                segments.append(GoalMetricSegment(
                    id: revision.id, version: version, unit: revision.previousMetric.unit,
                    periodLabel: "v\(version)（调整前）", summary: prior.primaryDisplay, evaluation: prior
                ))
                lowerVersion = revision.version
                lowerDate = revision.changedAt
            }
            segments.append(GoalMetricSegment(
                id: goal.primaryMetric.id, version: goal.version, unit: goal.primaryMetric.unit,
                periodLabel: "v\(goal.version)（当前）", summary: primaryEval.primaryDisplay, evaluation: primaryEval
            ))
        } else if goal.primaryMetric != goal.originalPrimaryMetric || !goal.revisions.isEmpty {
            originalPrimaryEval = try evaluateMetric(
                goal.originalPrimaryMetric, milestones: goal.milestones, observations: primaryObs, frame: frame
            )
        }

        let allRequiredMetrics = [primaryEval] + supplementalEvals.filter(\.required)
        let requiredMilestonesOK = goal.milestones.filter(\.required).allSatisfy { $0.verdict == .passed }
        let allRequiredMet = allRequiredMetrics.allSatisfy { $0.status.isMet } &&
            (goal.primaryMetric.kind != .milestone || requiredMilestonesOK)

        let stageExpectation = computeStageExpectation(
            goal: goal,
            primary: primaryEval,
            currentWeekIndex: currentWeekIndex
        )

        let pendingDeliverables = goalObs.filter {
            !$0.isOutsideCycle && $0.verdict == .pendingVerification
        }.count

        return GoalEvaluation(
            goalID: goal.id,
            primary: primaryEval,
            supplementals: supplementalEvals,
            originalPrimary: originalPrimaryEval,
            incompatibleSegments: segments,
            allRequiredMet: allRequiredMet,
            nextStageExpectation: stageExpectation,
            pendingDeliverableCount: pendingDeliverables,
            outsideCycleObservationCount: outsideCount
        )
    }

    package static func areUnitsCompatible(_ lhs: GoalMetric, _ rhs: GoalMetric) -> Bool {
        lhs.kind == rhs.kind && lhs.unit.trimmingCharacters(in: .whitespacesAndNewlines) == rhs.unit.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package static func evaluateMetric(
        _ metric: GoalMetric,
        milestones: [GoalMilestone],
        observations: [GoalObservation],
        cycle: GoalCycle,
        currentWeekIndex: Int?,
        now: Date
    ) throws -> GoalMetricEvaluation {
        let frame = try Frame(cycle: cycle, currentWeekIndex: currentWeekIndex, now: now)
        return try evaluateMetric(metric, milestones: milestones, observations: observations, frame: frame)
    }

    /// One calendar projection is shared by all metric series in a review.
    /// A selected week is half-open, whereas a live reading at 'now' is valid.
    private struct Frame {
        let cycle: GoalCycle
        let windows: [GoalWeekWindow]
        let now: Date
        let start: Date
        let executionEnd: Date
        let limit: Date
        var seriesStart: Date?
        var seriesEnd: Date?
        var weekIndex: Int

        init(cycle: GoalCycle, currentWeekIndex: Int?, now: Date) throws {
            let weeks = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }
            guard let first = weeks.first, let last = weeks.last else {
                throw GoalCyclePolicy.ValidationError(field: "执行周", message: "周期没有有效执行周。")
            }
            let selected = min(last.index, max(first.index, currentWeekIndex ?? last.index))
            let end = min(last.endExclusive, cycle.endedEarlyAt ?? last.endExclusive)
            self.cycle = cycle
            self.windows = weeks
            self.now = now
            self.start = first.start
            self.executionEnd = end
            let cutoff = min(weeks[selected - 1].endExclusive, end)
            self.limit = cutoff
            self.weekIndex = weeks.last { $0.start < cutoff && $0.start <= now }?.index ?? first.index
        }

        func withinLimit(_ date: Date) -> Bool { date <= now && date < limit }

        func includes(_ observation: GoalObservation) -> Bool {
            observation.cycleID == cycle.id && !observation.isOutsideCycle &&
                observation.effectiveAt >= start && withinLimit(observation.effectiveAt)
        }

        // Series membership was already resolved by version, including ties at
        // the exact adjustment timestamp. Only the habit denominator needs the
        // segment's civil-week boundaries.
        func series(from date: Date?, until end: Date? = nil) -> Frame {
            var segment = self
            segment.seriesStart = date
            segment.seriesEnd = end
            if let end {
                segment.weekIndex = windows.last { $0.start < end && $0.start <= now }?.index ?? 1
            }
            return segment
        }

        func milestones(_ milestones: [GoalMilestone], for metric: GoalMetric) -> [GoalMilestone] {
            milestones.map { node in
                var adjusted = node
                let requiresProof = metric.kind == .milestone && metric.requiresEvidence
                if node.verdict == .passed,
                   (node.verifiedAt.map(withinLimit) == false || (requiresProof && !node.hasEvidence)) {
                    adjusted.verdict = .pendingVerification
                    adjusted.verifiedAt = nil
                }
                return adjusted
            }
        }
    }

    private static func evaluateMetric(
        _ metric: GoalMetric, milestones: [GoalMilestone], observations: [GoalObservation], frame: Frame
    ) throws -> GoalMetricEvaluation {
        let windows = frame.windows
        let cycle = frame.cycle
        let now = frame.now
        let currentWeekIndex = frame.weekIndex
        try metric.validate(executionWeeks: cycle.executionWeeks)
        let milestones = frame.milestones(milestones, for: metric)
        let sorted = try observations.filter { frame.includes($0) }.map { value in
            try value.validate(metric: metric)
            var normalized = value
            if metric.requiresEvidence && value.verdict == .passed && !value.hasEvidence {
                normalized.verdict = .pendingVerification
            }
            return normalized
        }.sorted {
            if $0.effectiveAt != $1.effectiveAt { return $0.effectiveAt < $1.effectiveAt }
            return $0.recordedAt < $1.recordedAt
        }
        let pendingCount = sorted.filter { $0.verdict == .pendingVerification }.count
        let latestAt = sorted.last(where: { $0.verdict != .revoked })?.effectiveAt
        let isStale = checkStale(metric: metric, latestAt: latestAt, windows: windows, currentWeekIndex: currentWeekIndex)

        switch metric.kind {
        case .count:
            let target = max(1, metric.targetCount ?? 1)
            // Distinct passed deliverables (or summed positive counts if deliverableKey absent).
            var distinctKeys = Set<String>()
            var legacyIDs = Set<UUID>()
            var passed = 0
            for obs in sorted where obs.verdict == .passed {
                let increment: Int
                if let key = obs.deliverableKey {
                    guard distinctKeys.insert(key.clean).inserted else { continue }
                    increment = 1
                } else {
                    guard legacyIDs.insert(obs.id).inserted else { continue }
                    increment = obs.count ?? 0
                }
                passed = try accumulated(passed, adding: increment)
            }
            let ratio = Double(passed) / Double(target)
            let met = passed >= target
            let primaryDisplay = "\(passed)/\(target)"
            var detailParts = ["\(primaryDisplay)\(metric.unit)（\(GoalMetricFormat.percent(ratio: ratio))）"]
            if pendingCount > 0 { detailParts.append("\(pendingCount) 项待验证") }
            if passed > target { detailParts.append("超额 +\(passed - target)\(metric.unit)") }
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .measured(progressRatio: ratio, met: met),
                primaryDisplay: primaryDisplay,
                detailDisplay: detailParts.joined(separator: " · "),
                clampedBarFraction: GoalMetricFormat.clampedProgress(ratio: ratio),
                isStale: isStale,
                pendingVerificationCount: pendingCount,
                latestObservationAt: latestAt,
                rawRatio: ratio,
                rawValue: Double(passed),
                passedCount: passed,
                totalCount: target
            )

        case .increase:
            guard let start = metric.startValue, let target = metric.targetValue, target > start else {
                throw GoalCyclePolicy.ValidationError(field: "指标配置", message: "数值提升指标起始值或目标值无效。")
            }
            let validSnapshots = sorted.filter { $0.verdict == .passed && $0.value != nil }
            guard let latest = validSnapshots.last, let current = latest.value else {
                return GoalMetricEvaluation(
                    id: metric.id,
                    metricName: metric.name,
                    kind: metric.kind,
                    unit: metric.unit,
                    required: metric.required,
                    status: .unrecorded,
                    primaryDisplay: GoalCyclePolicy.unrecordedMark,
                    detailDisplay: "起始 \(GoalMetricFormat.number(start))\(metric.unit) → 目标 \(GoalMetricFormat.number(target))\(metric.unit)",
                    clampedBarFraction: nil,
                    isStale: isStale,
                    pendingVerificationCount: pendingCount,
                    latestObservationAt: nil,
                    rawRatio: nil,
                    rawValue: nil,
                    passedCount: nil,
                    totalCount: nil
                )
            }
            let ratio = try GoalCyclePolicy.progress(value: current, from: start, to: target)
            // Unrounded threshold check.
            let met = current >= target
            let pct = GoalMetricFormat.percent(ratio: ratio)
            var detail = "当前 \(GoalMetricFormat.number(current))\(metric.unit)（起始 \(GoalMetricFormat.number(start)) → 目标 \(GoalMetricFormat.number(target))\(metric.unit)）"
            if ratio < 0 { detail += " · 低于起始" }
            if ratio > 1 { detail += " · 超额" }
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .measured(progressRatio: ratio, met: met),
                primaryDisplay: pct,
                detailDisplay: detail,
                clampedBarFraction: GoalMetricFormat.clampedProgress(ratio: ratio),
                isStale: isStale,
                pendingVerificationCount: pendingCount,
                latestObservationAt: latest.effectiveAt,
                rawRatio: ratio,
                rawValue: current,
                passedCount: nil,
                totalCount: nil
            )

        case .decrease:
            guard let start = metric.startValue, let target = metric.targetValue, target < start else {
                throw GoalCyclePolicy.ValidationError(field: "指标配置", message: "数值降低指标起始值或目标值无效。")
            }
            let validSnapshots = sorted.filter { $0.verdict == .passed && $0.value != nil }
            guard let latest = validSnapshots.last, let current = latest.value else {
                return GoalMetricEvaluation(
                    id: metric.id,
                    metricName: metric.name,
                    kind: metric.kind,
                    unit: metric.unit,
                    required: metric.required,
                    status: .unrecorded,
                    primaryDisplay: GoalCyclePolicy.unrecordedMark,
                    detailDisplay: "起始 \(GoalMetricFormat.number(start))\(metric.unit) → 目标 \(GoalMetricFormat.number(target))\(metric.unit)",
                    clampedBarFraction: nil,
                    isStale: isStale,
                    pendingVerificationCount: pendingCount,
                    latestObservationAt: nil,
                    rawRatio: nil,
                    rawValue: nil,
                    passedCount: nil,
                    totalCount: nil
                )
            }
            let ratio = try GoalCyclePolicy.progress(value: current, from: start, to: target)
            // Unrounded threshold check.
            let met = current <= target
            let pct = GoalMetricFormat.percent(ratio: ratio)
            var detail = "当前 \(GoalMetricFormat.number(current))\(metric.unit)（起始 \(GoalMetricFormat.number(start)) → 目标 \(GoalMetricFormat.number(target))\(metric.unit)）"
            if ratio < 0 { detail += " · 高于起始" }
            if ratio > 1 { detail += " · 超额" }
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .measured(progressRatio: ratio, met: met),
                primaryDisplay: pct,
                detailDisplay: detail,
                clampedBarFraction: GoalMetricFormat.clampedProgress(ratio: ratio),
                isStale: isStale,
                pendingVerificationCount: pendingCount,
                latestObservationAt: latest.effectiveAt,
                rawRatio: ratio,
                rawValue: current,
                passedCount: nil,
                totalCount: nil
            )

        case .milestone:
            let requiredNodes = milestones.filter(\.required)
            let evaluatedNodes = requiredNodes.isEmpty ? milestones : requiredNodes
            let total = evaluatedNodes.count
            guard total > 0 else {
                return GoalMetricEvaluation(
                    id: metric.id,
                    metricName: metric.name,
                    kind: metric.kind,
                    unit: metric.unit,
                    required: metric.required,
                    status: .unrecorded,
                    primaryDisplay: GoalCyclePolicy.unrecordedMark,
                    detailDisplay: "尚未定义必需里程碑节点",
                    clampedBarFraction: nil,
                    isStale: isStale,
                    pendingVerificationCount: pendingCount,
                    latestObservationAt: nil,
                    rawRatio: nil,
                    rawValue: nil,
                    passedCount: 0,
                    totalCount: 0
                )
            }
            let passed = evaluatedNodes.filter { $0.verdict == .passed }.count
            let ratio = Double(passed) / Double(total)
            let met = passed >= total
            let unpassedTitles = evaluatedNodes.filter { $0.verdict != .passed }.map(\.title)
            let detail = unpassedTitles.isEmpty
                ? "全部必需里程碑已通过（\(passed)/\(total)）"
                : "通过 \(passed)/\(total) · 未通过：\(unpassedTitles.prefix(3).joined(separator: "、"))"
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .measured(progressRatio: ratio, met: met),
                primaryDisplay: "\(passed)/\(total)",
                detailDisplay: detail,
                clampedBarFraction: GoalMetricFormat.clampedProgress(ratio: ratio),
                isStale: isStale,
                pendingVerificationCount: evaluatedNodes.filter { $0.verdict == .pendingVerification }.count,
                latestObservationAt: evaluatedNodes.compactMap(\.verifiedAt).max(),
                rawRatio: ratio,
                rawValue: Double(passed),
                passedCount: passed,
                totalCount: total
            )

        case .habit:
            let weeklyTarget = max(1, metric.weeklyTargetCount ?? 1)
            let validObs = sorted.filter { $0.verdict == .passed && $0.count != nil }
            let targetWeekIdx = currentWeekIndex
            // Group weekly counts by execution week.
            var countByWeek = [Int: Int]()
            var observedWeeks = Set<Int>()
            for obs in validObs {
                if let win = windows.first(where: { $0.contains(obs.effectiveAt) }) {
                    observedWeeks.insert(win.index)
                    countByWeek[win.index] = try accumulated(countByWeek[win.index, default: 0], adding: obs.count ?? 0)
                }
            }
            // Distinguish unrecorded week from explicitly observed 0.
            let hasCurrentWeekRecord = observedWeeks.contains(targetWeekIdx)
            let currentWeekCount = countByWeek[targetWeekIdx] ?? 0
            let currentWeekMet = currentWeekCount >= weeklyTarget

            let startsAt = max(cycle.activatedAt ?? frame.start, frame.seriesStart ?? frame.start)
            let endsAt = min(frame.limit, frame.seriesEnd ?? frame.limit)
            let eligibleWeeks = windows.filter { win in
                win.start <= now && win.start < endsAt && win.endExclusive > startsAt
            }
            let metWeeks = eligibleWeeks.filter { (countByWeek[$0.index] ?? 0) >= weeklyTarget }.count
            let eligibleCount = eligibleWeeks.count
            let weekRatio = eligibleCount > 0 ? Double(metWeeks) / Double(eligibleCount) : 0

            if observedWeeks.isEmpty {
                return GoalMetricEvaluation(
                    id: metric.id,
                    metricName: metric.name,
                    kind: metric.kind,
                    unit: metric.unit,
                    required: metric.required,
                    status: .unrecorded,
                    primaryDisplay: GoalCyclePolicy.unrecordedMark,
                    detailDisplay: "每周目标 \(weeklyTarget)\(metric.unit.isEmpty ? "次" : metric.unit) · 尚无记录",
                    clampedBarFraction: nil,
                    isStale: isStale,
                    pendingVerificationCount: pendingCount,
                    latestObservationAt: nil,
                    rawRatio: nil,
                    rawValue: nil,
                    passedCount: 0,
                    totalCount: eligibleCount
                )
            }

            let unitSuffix = metric.unit.isEmpty ? "次" : metric.unit
            let primaryDisplay: String
            let weekStateText: String
            if !hasCurrentWeekRecord {
                primaryDisplay = GoalCyclePolicy.unrecordedMark
                weekStateText = "本周未记录"
            } else {
                primaryDisplay = "\(currentWeekCount)/\(weeklyTarget)\(unitSuffix)"
                weekStateText = currentWeekMet ? "本周达标" : "本周未达"
            }
            let detail = "\(weekStateText) · 达标周数 \(metWeeks)/\(eligibleCount) 周"
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .habit(
                    weekCount: currentWeekCount,
                    weekTarget: weeklyTarget,
                    weekMet: currentWeekMet,
                    metWeeks: metWeeks,
                    eligibleWeeks: eligibleCount
                ),
                primaryDisplay: primaryDisplay,
                detailDisplay: detail,
                clampedBarFraction: GoalMetricFormat.clampedProgress(ratio: weekRatio),
                isStale: isStale,
                pendingVerificationCount: pendingCount,
                latestObservationAt: validObs.last?.effectiveAt,
                rawRatio: weekRatio,
                rawValue: Double(currentWeekCount),
                passedCount: metWeeks,
                totalCount: eligibleCount
            )

        case .manual:
            let nonRevoked = sorted.filter { $0.verdict != .revoked }
            guard let latest = nonRevoked.last else {
                return GoalMetricEvaluation(
                    id: metric.id,
                    metricName: metric.name,
                    kind: metric.kind,
                    unit: metric.unit,
                    required: metric.required,
                    status: .manual(.pendingVerification),
                    primaryDisplay: GoalVerdict.pendingVerification.label,
                    detailDisplay: "人工定性验收，不生成百分比",
                    clampedBarFraction: nil,
                    isStale: isStale,
                    pendingVerificationCount: 0,
                    latestObservationAt: nil,
                    rawRatio: nil,
                    rawValue: nil,
                    passedCount: nil,
                    totalCount: nil
                )
            }
            let effectiveVerdict: GoalVerdict = (metric.requiresEvidence && latest.verdict == .passed && !latest.hasEvidence)
                ? .pendingVerification
                : latest.verdict
            let detail = effectiveVerdict == .pendingVerification && metric.requiresEvidence && !latest.hasEvidence
                ? "缺少验收依据，暂存为待验证"
                : (latest.note.clean.isEmpty ? effectiveVerdict.label : latest.note.clean)
            return GoalMetricEvaluation(
                id: metric.id,
                metricName: metric.name,
                kind: metric.kind,
                unit: metric.unit,
                required: metric.required,
                status: .manual(effectiveVerdict),
                primaryDisplay: effectiveVerdict.label,
                detailDisplay: detail,
                clampedBarFraction: nil, // Never fabricate a percentage for qualitative manual verification.
                isStale: isStale,
                pendingVerificationCount: effectiveVerdict == .pendingVerification ? 1 : 0,
                latestObservationAt: latest.effectiveAt,
                rawRatio: nil,
                rawValue: nil,
                passedCount: nil,
                totalCount: nil
            )
        }
    }

    private static func accumulated(_ total: Int, adding value: Int) throws -> Int {
        let (sum, overflow) = total.addingReportingOverflow(value)
        guard !overflow, value >= 0 else {
            throw GoalCyclePolicy.ValidationError(field: "次数", message: "累计次数超出范围，请核对原始记录。")
        }
        return sum
    }

    private static func checkStale(
        metric: GoalMetric,
        latestAt: Date?,
        windows: [GoalWeekWindow],
        currentWeekIndex: Int?
    ) -> Bool {
        guard let currentWeekIndex, !metric.checkWeeks.isEmpty else { return false }
        let dueChecks = metric.checkWeeks.filter { $0 <= currentWeekIndex }
        guard let lastCheckWeek = dueChecks.max(),
              let window = windows.first(where: { $0.index == lastCheckWeek }) else { return false }
        guard let latestAt else { return true }
        return latestAt < window.start
    }

    private static func computeStageExpectation(
        goal: GoalItem,
        primary: GoalMetricEvaluation,
        currentWeekIndex: Int?
    ) -> GoalStageExpectation? {
        let sorted = goal.milestones.sorted { $0.weekIndex < $1.weekIndex }
        guard !sorted.isEmpty else { return nil }
        let week = currentWeekIndex ?? 1
        let target = sorted.first(where: { $0.weekIndex >= week }) ?? sorted.last!
        let isDue = target.weekIndex == week
        let isPastDue = target.weekIndex < week && target.verdict != .passed
        var gap: String?
        if let expected = target.expectedValue, let raw = primary.rawValue,
           (primary.kind == .decrease ? raw > expected : raw < expected) {
            let diff = abs(expected - raw)
            gap = "阶段预期 \(GoalMetricFormat.number(expected))\(primary.unit)，当前 \(GoalMetricFormat.number(raw))\(primary.unit)（差 \(GoalMetricFormat.number(diff))\(primary.unit)）"
        } else if !target.expectedLabel.isEmpty {
            gap = "第 \(target.weekIndex) 周预期：\(target.expectedLabel)"
        }
        return GoalStageExpectation(milestone: target, isDueThisWeek: isDue, isPastDue: isPastDue, gapDescription: gap)
    }
}
