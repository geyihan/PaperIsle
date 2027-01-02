import Foundation
import IsleCore
import IslePlanning
import IsleStorage
import Testing
@testable import PaperIsle

// Acceptance probes for the first cb40e89 return. All records are synthetic.
// Run only in a disposable review copy with the project's test launcher.
@MainActor
@Suite("目标管理 · 独立验收复测", .serialized)
struct GoalsReturnReviewTests {
    @MainActor private final class Scenario {
        let home: URL
        let store: GoalStore
        let plans: PlanStore
        let cycle: GoalCycle
        let goal: GoalItem
        let time: TimeBox
        var now: Date { time.instant }
        @MainActor final class TimeBox {
            var instant: Date
            init(_ value: Date) { instant = value }
        }
        init() throws {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            self.home = home
            let zone = try #require(TimeZone(secondsFromGMT: 0))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let first = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 9)))
            let time = TimeBox(first)
            self.time = time
            plans = PlanStore(home: home, weekClock: { time.instant }, weekCatalog: { false })
            let store = GoalStore(home: home, clock: { time.instant })
            self.store = store
            let draft = try store.createCycleDraft(title: "验收周期", startDate: first, executionWeeks: 12, timeZone: zone)
            goal = try store.addGoal(GoalItem(cycleID: draft.id, title: "甲", expectedOutcome: "六篇", acceptanceCriteria: "通过", targetWeek: 12, primaryMetric: GoalMetric(name: "篇数", kind: .count, unit: "篇", targetCount: 6)))
            _ = try store.activateCycle(draft.id)
            cycle = try #require(store.cycles.first)
        }
        func advance(_ days: Int) { time.instant.addTimeInterval(TimeInterval(days * 24 * 60 * 60)) }
        func addTask(_ title: String, key: EntryKey? = nil, parent: UUID? = nil) throws -> PlanItem {
            let item = PlanItem(title: title, origin: .local, key: key, localParentID: parent)
            try plans.save(item, replacing: nil)
            return try #require(plans.items.first { $0.id == item.id })
        }
        func snapshots() throws -> [GoalTaskSnapshot] {
            try GoalStore.taskSnapshots(from: plans.items, preferences: plans.preferences, catalog: nil,
                omniEnabled: false, mountedLibraryIDs: [], weekWindow: GoalCycleCalendar.windows(for: cycle)[0], now: now)
        }
        func confirm(_ item: PlanItem) throws {
            let draft = GoalCommitmentDraftItem(goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity)
            _ = try store.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: [draft], tasks: snapshots())
        }
        func record(_ key: String) throws {
            _ = try store.recordObservation(GoalObservation(cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                kind: .deliverable, deliverableKey: key, effectiveAt: now, recordedAt: now, count: 1, unit: "篇",
                verdict: .passed, evidenceSummary: "复核"))
        }
    }

    @Test("未排期本地任务支持候选周调整、持久化与周结算")
    func unscheduledLocalTaskCandidateWeekAndSettlement() throws {
        let s = try Scenario()
        defer { try? FileManager.default.removeItem(at: s.home) }

        let created = s.store.createLocalTaskAndLink(
            title: "未排期任务", planned: nil, toGoal: s.goal.id, candidateWeekIndex: 2, in: s.plans
        )
        let task = try #require(created.task)
        let links = s.store.links(for: s.cycle.id)
        #expect(links.count == 1)
        let link = try #require(links.first)
        #expect(link.candidateWeekIndex == 2)

        let scope = try s.plans.preferences.workScope.resolve(catalog: nil)
        let filter = try TaskBoardProjection.GoalFilter(
            goalID: s.goal.id, links: links, items: s.plans.items,
            scope: scope, omniEnabled: false, mountedLibraries: []
        )
        #expect(filter.instances == [task.reviewIdentity])

        try s.store.setCandidateWeek(linkID: link.id, weekIndex: 1)
        try s.confirm(task)
        let reloadedPlans = PlanStore(home: s.home)
        #expect(reloadedPlans.items.count == 1)
        let reloadedTask = try #require(reloadedPlans.items.first)
        #expect(reloadedTask.id == task.id)
        #expect(reloadedTask.planned == nil)
        #expect(reloadedTask.due == nil)
        let reloadedLinks = GoalStore(home: s.home).links(for: s.cycle.id)
        #expect(reloadedLinks.count == 1)
        #expect(reloadedLinks.first?.id == link.id)
        #expect(reloadedLinks.first?.candidateWeekIndex == 1)

        s.advance(1)
        var done = task
        done.status = .done
        done.completed = s.now
        try s.plans.save(done, replacing: task)
        s.advance(6)
        _ = try s.store.settleWeek(cycleID: s.cycle.id, weekIndex: 1, tasks: s.snapshots())
        let settlement = try #require(GoalStore(home: s.home).settlements.first)
        #expect(settlement.fulfilledCount == 1)
        #expect(settlement.totalCount == 1)
    }

    @Test("R01 仅关联的任务失去资料库访问后不得出现在复盘正文")
    func restrictedLinkedTitle() throws {
        let s = try Scenario()
        let item = try s.addTask("样本标题-B", key: EntryKey(library: UUID(), document: UUID()))
        _ = try s.store.linkTask(item, toGoal: s.goal.id, isPrimary: true)
        let snaps = try s.snapshots()
        let snapshot = try #require(snaps.first)
        try #require(snapshot.isRestrictedByScope)
        var options = GoalReviewPreviewOptions(from: nil)
        options.sections = [.projectsAndMaterials]
        options.includeTaskTitles = true
        let preview = try GoalReviewMarkdownBuilder.buildPreview(cycle: s.cycle, goals: s.store.goals,
            observations: [], links: s.store.links, commitments: [], settlements: [], items: s.plans.items,
            preferences: s.plans.preferences, catalog: nil, omniEnabled: false, mountedLibraryIDs: [],
            planGeneration: s.plans.generation, goalGeneration: s.store.generation, options: options,
            targetLibraryID: nil, targetLibraryName: nil, targetLibraryIsSharedOrEditable: false, now: s.now)
        let included = preview.markdown.contains(item.title)
        print("R01 restricted=true included=\(included) suppressed=\(preview.hasRestrictedContent)")
        #expect(!included)
    }

    @Test("R02 本周一不可提前结算本周")
    func earlySettlement() throws {
        let s = try Scenario()
        try s.confirm(s.addTask("行动"))
        let tasks = try s.snapshots()
        do { _ = try s.store.settleWeek(cycleID: s.cycle.id, weekIndex: 1, tasks: tasks) }
        catch is GoalCyclePolicy.ValidationError { }
        let n = s.store.settlements.count
        #expect(n == 0)
    }

    @Test("R03 第三周不能向第一周倒填新承诺")
    func expiredWeek() throws {
        let s = try Scenario()
        let task = try s.addTask("行动")
        s.advance(14)
        do { try s.confirm(task) } catch is GoalCyclePolicy.ValidationError { }
        let interval = s.store.commitments.first.map { $0.effectiveEnd.timeIntervalSince($0.effectiveStart) }
        print("R03 duration=\(String(describing: interval))")
        let n = s.store.commitments.count
        #expect(n == 0)
    }

    @Test("R04 周三提前结束后周四完成不可兑现")
    func endCutoff() throws {
        let s = try Scenario()
        let task = try s.addTask("行动")
        try s.confirm(task)
        s.advance(2)
        try s.store.endCycleEarly(s.cycle.id, reason: "结束")
        s.advance(1)
        var done = task
        done.status = .done
        done.completed = s.now
        try s.plans.save(done, replacing: task)
        s.advance(4)
        let frozen = try s.store.settleWeek(cycleID: s.cycle.id, weekIndex: 1, tasks: s.snapshots())
        print("R04 earned=\(frozen.fulfilledCount)/\(frozen.totalCount)")
        #expect(frozen.fulfilledCount == 0)
    }

    @Test("R05 甲目标的失败回执不能把任务挂到乙目标")
    func receiptMustBindOriginalTarget() throws {
        let s = try Scenario()
        let b = try s.store.addGoal(GoalItem(cycleID: s.cycle.id, title: "乙", expectedOutcome: "两项", acceptanceCriteria: "通过",
            targetWeek: 12, primaryMetric: GoalMetric(name: "项数", kind: .count, unit: "项", targetCount: 2)))
        s.store.beforeCommitHook = { throw Problem("模拟关联中断") }
        let failed = s.store.createLocalTaskAndLink(title: "甲的行动", estimatedMinutes: 15,
            toGoal: s.goal.id, candidateWeekIndex: 1, in: s.plans)
        s.store.beforeCommitHook = nil
        try #require(failed.receipt.needsLinkRetry && s.plans.items.count == 1)
        do { _ = try s.store.retryMissingTaskLinks(receipt: failed.receipt, toGoal: b.id, candidateWeekIndex: 2, in: s.plans) }
        catch is GoalCyclePolicy.ValidationError { }
        let wrong = s.store.links.contains { $0.goalID == b.id }
        print("R05 wrongGoal=\(wrong)")
        #expect(!wrong)
    }

    @Test("R06 大纲超限必须在写入首个任务前拒绝")
    func outlineAtomicPreflight() throws {
        let s = try Scenario()
        let text = (0...PlanPolicy.maxDepth).map { String(repeating: "  ", count: $0) + "- [ ] 行\($0)" }.joined(separator: "\n")
        do {
            let preview = try GoalOutlineParser.parse(text: text, documentKey: GoalDocumentRef(library: UUID(), document: UUID()),
                documentModified: s.now, goalID: s.goal.id, goalVersion: s.goal.version, workScopeSignature: "test", existingTasks: [])
            _ = try s.store.commitOutlinePreview(preview, currentBody: text, currentModified: s.now,
                libraryName: "临时样本", planStore: s.plans, workScopeSignature: "test")
        } catch { print("R06 rejected=\(type(of: error))") }
        let reopened = PlanStore(home: s.home)
        try #require(reopened.issue == nil)
        let saved = reopened.items.count
        print("R06 persisted=\(saved) links=\(s.store.links.count) receipt=\(s.store.pendingReceipt != nil)")
        #expect(saved == 0)
    }

    @Test("R07 回看第一周不得计入第二周的新成果")
    func historyCutoff() throws {
        let s = try Scenario()
        try s.record("A")
        s.advance(7)
        try s.record("B")
        let result = try GoalMetricEngine.evaluate(goal: s.goal, observations: s.store.observations,
            cycle: s.cycle, currentWeekIndex: 1, now: s.now)
        print("R07 week1=\(result.primary.primaryDisplay)")
        #expect(result.primary.primaryDisplay == "1/6")
    }

    @Test("R08 用实际调整表单的同一指标标识保存新单位并保留历史")
    func unitRevision() throws {
        let s = try Scenario()
        try s.record("A")
        s.advance(1)
        var next = s.goal.primaryMetric
        next.unit = "本"
        do {
            let updated = try s.store.adjustGoal(goalID: s.goal.id, newMetric: next, reason: "换口径")
            #expect(updated.revisions.last?.unitIncompatible == true)
            #expect(s.store.observations.first?.unit == "篇")
        } catch {
            print("R08 error=\(error.localizedDescription)")
            Issue.record("按真实表单保留原指标标识后，已有观测阻止了单位调整")
        }
    }

    @Test("R09 清除外部副本后已打开的目标与重读磁盘一致")
    func activeStoreAfterCleanup() throws {
        let s = try Scenario()
        try s.plans.merge([OmniPlanRecord(id: "sample-remote", title: "合成数据", project: nil, tags: [],
            planned: s.now, due: nil, completed: nil, status: .open)], links: [], at: s.now)
        let item = try #require(s.plans.items.first { $0.origin == .omniFocus })
        _ = try s.store.linkTask(item, toGoal: s.goal.id, isPrimary: false)
        _ = try s.plans.clearRemote()
        let other = GoalStore(home: s.home)
        try #require(other.issue == nil && other.links.isEmpty)
        let stale = s.store.links.count
        var canSave = true
        do { try s.record("本机") } catch { canSave = false }
        print("R09 disk=\(other.links.count) memory=\(stale) canSave=\(canSave)")
        #expect(stale == 0 && canSave)
    }

    @Test("R10 归档后不可静默加挂任务")
    func archivedWrite() throws {
        let s = try Scenario()
        let task = try s.addTask("行动")
        s.advance(84)
        try s.store.archiveCycle(s.cycle.id)
        try #require(s.store.cycles.first?.status == .archived)
        do { _ = try s.store.linkTask(task, toGoal: s.goal.id, isPrimary: true) }
        catch is GoalCyclePolicy.ValidationError { }
        let n = s.store.links.count
        #expect(n == 0)
    }

    @Test("R11 同周记录通过持久化后不应超出当前累计器的容量")
    func countInputBound() throws {
        let s = try Scenario()
        let goal = try s.store.addGoal(GoalItem(cycleID: s.cycle.id, title: "练习", expectedOutcome: "每周三次", acceptanceCriteria: "完成",
            targetWeek: 12, primaryMetric: GoalMetric(name: "次数", kind: .habit, unit: "次", weeklyTargetCount: 3)))
        for n in [Int.max, 1] {
            do {
                _ = try s.store.recordObservation(GoalObservation(cycleID: s.cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                    kind: .habitCount, effectiveAt: s.now, recordedAt: s.now, count: n, unit: "次", verdict: .passed, evidenceSummary: "样本"))
            } catch is GoalCyclePolicy.ValidationError { }
            s.advance(1)
        }
        let read = GoalStore(home: s.home)
        try #require(read.issue == nil)
        let values = read.observations.filter { $0.verdict == .passed }.compactMap(\.count)
        var total = 0
        for value in values {
            let addition = total.addingReportingOverflow(value)
            if addition.overflow {
                print("R11 persisted=\(values.count) wouldOverflow=true")
                Issue.record("已落盘的通过记录会使当前周累计器溢出")
                return
            }
            total = addition.partialValue
        }
    }

    @Test("R12 用精确转换检查数值百分比的当前格式化分支")
    func numericFormattingBound() throws {
        let s = try Scenario()
        let goal = try s.store.addGoal(GoalItem(cycleID: s.cycle.id, title: "数值", expectedOutcome: "提高", acceptanceCriteria: "提高到一",
            targetWeek: 12, primaryMetric: GoalMetric(name: "数目", kind: .increase, unit: "项", startValue: 0, targetValue: 1)))
        do {
            _ = try s.store.recordObservation(GoalObservation(cycleID: s.cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                kind: .numeric, effectiveAt: s.now, recordedAt: s.now, value: 1e18, unit: "项", verdict: .passed, evidenceSummary: "样本"))
        } catch is GoalCyclePolicy.ValidationError { return }
        let read = GoalStore(home: s.home)
        try #require(read.issue == nil)
        let value = try #require(read.observations.first?.value)
        // Mirrors the original percent formatter until its potentially trapping conversion.
        let scaled = (value * 1000).rounded() / 10
        let representable = scaled.truncatingRemainder(dividingBy: 1) != 0 || Int(exactly: scaled) != nil
        print("R12 persisted=\(value) percent=\(scaled) representable=\(representable)")
        #expect(representable)
    }

    @Test("R13 父项与子项分两批勾选仍须排除双计")
    func splitSelection() throws {
        let s = try Scenario()
        let p = try s.addTask("父")
        let c = try s.addTask("子", parent: p.id)
        try #require(c.localParentID == p.id)
        try s.confirm(p)
        do { try s.confirm(c) } catch is GoalCyclePolicy.ValidationError { }
        let count = s.store.commitments.filter { $0.countsInDenominator }.count
        print("R13 denominator=\(count)")
        #expect(count == 1)
    }

    @Test("R14 要求证据的里程碑不可空证据直接通过")
    func missingEvidence() throws {
        let s = try Scenario()
        let node = GoalMilestone(weekIndex: 1, title: "阶段", required: true)
        let goal = try s.store.addGoal(GoalItem(cycleID: s.cycle.id, title: "交付", expectedOutcome: "通过", acceptanceCriteria: "提交证明",
            targetWeek: 12, primaryMetric: GoalMetric(name: "验收", kind: .milestone, requiresEvidence: true), milestones: [node]))
        do { try s.store.updateMilestoneVerdict(goalID: goal.id, milestoneID: node.id, verdict: .passed) }
        catch is GoalCyclePolicy.ValidationError { }
        let updated = try #require(s.store.goals.first { $0.id == goal.id })
        let marked = updated.milestones.first?.verdict == .passed
        #expect(!marked)
    }

    @Test("R15 对照组，已结算后按原实例读取且重启不改变成绩")
    func validSettlementControl() throws {
        let s = try Scenario()
        let task = try s.addTask("行动")
        try s.confirm(task)
        s.advance(1)
        var done = task
        done.status = .done
        done.completed = s.now
        try s.plans.save(done, replacing: task)
        s.advance(6)
        _ = try s.store.settleWeek(cycleID: s.cycle.id, weekIndex: 1, tasks: s.snapshots())
        let archive = GoalStore(home: s.home)
        let report = try #require(archive.settlements.first)
        #expect(report.fulfilledCount == 1 && report.totalCount == 1)
    }
}
