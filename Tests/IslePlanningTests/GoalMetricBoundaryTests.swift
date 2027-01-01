import Foundation
import Testing
@testable import IslePlanning

@Suite("目标指标边界与历史口径")
struct GoalMetricBoundaryTests {
    private struct Fixture {
        let cycle: GoalCycle
        let first: Date
        let boundary: Date
        let second: Date

        init() throws {
            let key = "2027-01-04"
            let start = try GoalCycleCalendar.decodeMonday(key, in: .gmt)
            cycle = GoalCycle(title: "合成周期", timeZoneID: TimeZone.gmt.identifier,
                              startWeekKey: key, status: .active, activatedAt: start,
                              createdAt: start, updatedAt: start)
            first = try GoalCycleCalendar.civilDayOffset(key, days: 1, in: .gmt).date
            let next = try GoalCycleCalendar.shiftMonday(key, byWeeks: 1, in: .gmt)
            boundary = next.start
            second = try GoalCycleCalendar.civilDayOffset(next.key, days: 1, in: .gmt).date
        }

        func goal(_ metric: GoalMetric) -> GoalItem {
            GoalItem(cycleID: cycle.id, title: "里程", expectedOutcome: "按量完成", acceptanceCriteria: "有记录",
                     targetWeek: cycle.executionWeeks, primaryMetric: metric, createdAt: first, updatedAt: first)
        }

        func observation(_ goal: GoalItem, _ metric: GoalMetric, at date: Date, value: Double) -> GoalObservation {
            GoalObservation(cycleID: cycle.id, goalID: goal.id, metricID: metric.id,
                            kind: .numeric, effectiveAt: date, recordedAt: date,
                            value: value, unit: metric.unit, verdict: .passed)
        }

        func revise(_ goal: GoalItem, to metric: GoalMetric) -> GoalItem {
            var updated = goal
            updated.version += 1
            updated.updatedAt = boundary
            updated.revisions.append(GoalRevision(
                version: updated.version, changedAt: boundary, reason: "调整口径",
                previousMetric: goal.primaryMetric, newMetric: metric,
                previousAcceptanceCriteria: goal.acceptanceCriteria, newAcceptanceCriteria: goal.acceptanceCriteria,
                observedSummaryAtChange: "50%", unitIncompatible: goal.primaryMetric.unit != metric.unit
            ))
            updated.primaryMetric = metric
            return updated
        }
    }

    @Test("写入前拒绝越界百分比和次数，旧档格式化不会发生整数转换溢出")
    func numericalLimits() throws {
        let f = try Fixture()
        let metric = GoalMetric(name: "进度", kind: .increase, unit: "公里", startValue: 0, targetValue: 1)
        let goal = f.goal(metric)
        let large = f.observation(goal, metric, at: f.first, value: 1e18)
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalMetricEngine.prepareObservation(large, for: goal, metric: metric, cycle: f.cycle, existing: [], now: f.first)
        }
        let habit = GoalMetric(name: "练习", kind: .habit, unit: "次", weeklyTargetCount: 3)
        let practice = f.goal(habit)
        let oversized = GoalObservation(cycleID: f.cycle.id, goalID: practice.id, metricID: habit.id,
                                        kind: .habitCount, effectiveAt: f.first, recordedAt: f.first,
                                        count: Int.max, unit: habit.unit, verdict: .passed)
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalMetricEngine.prepareObservation(oversized, for: practice, metric: habit, cycle: f.cycle, existing: [], now: f.first)
        }
        for value in [1e20, -1e20, Double.greatestFiniteMagnitude] {
            for label in [GoalMetricFormat.number(value), GoalMetricFormat.percent(ratio: value)] {
                #expect(!label.isEmpty)
                #expect(!label.lowercased().contains("inf"))
                #expect(!label.lowercased().contains("nan"))
            }
        }
        #expect(GoalMetricFormat.percent(ratio: 2.0 / 3.0) == "66.7%")
        #expect(GoalMetricFormat.percent(ratio: -0.5) == "-50%")
    }

    @Test("重读同周累计超限的记录应报告异常，不返回错误的总数")
    func legacyHabitOverflow() throws {
        let f = try Fixture()
        let metric = GoalMetric(name: "练习", kind: .habit, unit: "次", weeklyTargetCount: 3)
        let goal = f.goal(metric)
        let records = [Int.max, 1].map { count in
            GoalObservation(cycleID: f.cycle.id, goalID: goal.id, metricID: metric.id,
                            kind: .habitCount, effectiveAt: f.first, recordedAt: f.first,
                            count: count, unit: metric.unit, verdict: .passed)
        }
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalMetricEngine.evaluateMetric(metric, milestones: [], observations: records,
                                                    cycle: f.cycle, currentWeekIndex: 1, now: f.second)
        }
    }

    @Test("周一起点的调整和新观测不改变上周的目标或已完成量")
    func historicalRevisionBoundary() throws {
        let f = try Fixture()
        let original = GoalMetric(name: "里程", kind: .increase, unit: "公里", startValue: 0, targetValue: 100)
        var revised = original
        revised.targetValue = 80
        let goal = f.revise(f.goal(original), to: revised)
        let records = [
            f.observation(goal, original, at: f.first, value: 50),
            f.observation(goal, revised, at: f.boundary, value: 80)
        ]
        let prior = try GoalMetricEngine.evaluate(goal: goal, observations: records, cycle: f.cycle,
                                                  currentWeekIndex: 1, now: f.second)
        #expect(prior.primary.rawValue == 50)
        #expect(prior.primary.primaryDisplay == "50%")
        let current = try GoalMetricEngine.evaluate(goal: goal, observations: records, cycle: f.cycle,
                                                    currentWeekIndex: 2, now: f.second)
        #expect(current.primary.primaryDisplay == "100%")
        #expect(current.originalPrimary?.primaryDisplay == "80%")
    }

    @Test("换单位后保留原段观测，复用和更换指标标识都不能跨段混算")
    func incompatibleUnitSegments() throws {
        let f = try Fixture()
        let original = GoalMetric(name: "里程", kind: .increase, unit: "公里", startValue: 0, targetValue: 1)
        for id in [original.id, UUID()] {
            let revised = GoalMetric(id: id, name: "里程", kind: .increase, unit: "米", startValue: 0, targetValue: 1000)
            let goal = f.revise(f.goal(original), to: revised)
            let old = f.observation(goal, original, at: f.first, value: 0.5)
            let current = f.observation(goal, revised, at: f.second, value: 750)
            let archive = GoalArchiveDocument(cycles: [f.cycle], goals: [goal], observations: [old, current])
            try archive.validate()
            let empty = try GoalMetricEngine.evaluate(goal: goal, observations: [old], cycle: f.cycle,
                                                      currentWeekIndex: 2, now: f.second)
            #expect(empty.primary.status == .unrecorded)
            let result = try GoalMetricEngine.evaluate(goal: goal, observations: archive.observations, cycle: f.cycle,
                                                       currentWeekIndex: 2, now: f.second)
            #expect(result.incompatibleSegments.map(\.unit) == ["公里", "米"])
            #expect(result.incompatibleSegments.map { $0.evaluation.primaryDisplay } == ["50%", "75%"])
            #expect(result.primary.rawValue == 750)
        }
    }

    @Test("要求证据的里程碑应以实际证据核验通过状态")
    func milestoneEvidence() throws {
        let f = try Fixture()
        let metric = GoalMetric(name: "阶段验收", kind: .milestone, requiresEvidence: true)
        var node = GoalMilestone(weekIndex: 1, title: "交付", verdict: .passed, verifiedAt: f.first)
        let pending = try GoalMetricEngine.evaluateMetric(metric, milestones: [node], observations: [],
                                                          cycle: f.cycle, currentWeekIndex: 1, now: f.first)
        #expect(!pending.status.isMet)
        node.evidenceSummary = "验收记录"
        let verified = try GoalMetricEngine.evaluateMetric(metric, milestones: [node], observations: [],
                                                           cycle: f.cycle, currentWeekIndex: 1, now: f.first)
        #expect(verified.status.isMet)
    }

    @Test("档案中的观测必须引用该目标当前或历史中存在的指标")
    func unknownMetricReference() throws {
        let f = try Fixture()
        let metric = GoalMetric(name: "进度", kind: .increase, unit: "公里", startValue: 0, targetValue: 1)
        let goal = f.goal(metric)
        let other = GoalMetric(name: "进度", kind: .increase, unit: "公里", startValue: 0, targetValue: 1)
        let orphan = f.observation(goal, other, at: f.first, value: 0.5)
        let archive = GoalArchiveDocument(cycles: [f.cycle], goals: [goal], observations: [orphan])
        #expect(throws: GoalCyclePolicy.ValidationError.self) { try archive.validate() }
    }
}
