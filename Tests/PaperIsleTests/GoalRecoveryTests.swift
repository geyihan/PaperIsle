import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("目标管理的快照冲突与故障恢复", .serialized)
struct GoalRecoveryTests {
    private enum Fixture {
        static let startKey = "2027-01-04"
        static let week = 1
        static let whitespace = UInt8(ascii: " ")
        static let notes = WeekNotes(summary: "手写复盘", improvements: "下周核对")
        static let finalNote = "按周核对完成"
        static let labels = ["周内完成", "尚未完成"]
    }

    /// All paths, including the two copies used by the replacement test, live
    /// underneath a unique run-scoped directory. Never adopt an existing home.
    private func isolated(_ body: (URL, Date) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        let directory = try LocalArchiveFile<GoalArchivePolicy>(home: root)
        let identity = try directory.directoryID()
        defer {
            do {
                let current = try LocalArchiveFile<GoalArchivePolicy>(home: root)
                if try current.directoryID() == identity {
                    try manager.removeItem(at: root)
                } else {
                    Issue.record("测试目录身份已变化，已保留现场")
                }
            } catch {
                Issue.record("目标恢复测试临时目录未能清理")
            }
        }
        let home = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try body(home, WeekPolicy.decode(Fixture.startKey))
    }

    /// Exercise both ordinary writes and readback while goals are unavailable.
    private func saveOrdinaryRecords(home: URL, start: Date) throws {
        let plans = PlanStore(home: home)
        let item = PlanItem(title: "仍可编辑的计划", planned: start)
        try plans.save(item, replacing: nil)
        try plans.saveWeek(start: start, notes: Fixture.notes, version: plans.generation)
        let reopened = PlanStore(home: home)
        #expect(reopened.issue == nil)
        #expect(reopened.items.map(\.id) == [item.id])
        #expect(reopened.weeks.first(where: { $0.start == start })?.notes == Fixture.notes)
    }

    @Test("D01 同一窗口模型的旧表单不得覆盖已保存的新版本")
    func staleEditorPreservesEarlierSave() throws {
        try isolated { home, start in
            let store = GoalStore(home: home, clock: { start })
            let draft = try store.createCycleDraft(title: "草稿", startDate: start)
            let revision = store.generation
            var first = draft
            first.title = "已保存内容"
            var stale = draft
            stale.title = "旧表单内容"
            try store.updateCycle(first, expectedRevision: revision)
            let committed = store.generation
            try #require(committed != revision)
            #expect(throws: Problem.self) {
                try store.updateCycle(stale, expectedRevision: revision)
            }
            let reopened = GoalStore(home: home)
            #expect(reopened.generation == committed)
            #expect(reopened.cycles.first?.title == first.title)
        }
    }

    @Test("D03 有效 JSON 达到体积上限可读，多一字节拒绝覆盖且原计划和手写周复盘可保存")
    func validJSONAtAndBeyondLimit() throws {
        try isolated { home, start in
            let file = home.appendingPathComponent(GoalArchivePolicy.file)
            let archive = GoalArchiveDocument()
            var bytes = try JSONEncoder().encode(archive)
            let limit = GoalArchivePolicy.maxBytes
            try #require(bytes.count < limit)
            bytes.append(Data(repeating: Fixture.whitespace, count: limit - bytes.count))
            try LocalArchiveFile<GoalArchivePolicy>(home: home).publish(bytes, replacing: nil)
            let atLimit = try GoalArchive(home: home).read()
            try #require(atLimit.revisionID == archive.revisionID)
            // Keep the JSON valid and the private file mode unchanged.
            do {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                let end = try handle.seekToEnd()
                try #require(end == UInt64(limit))
                try handle.write(contentsOf: Data([Fixture.whitespace]))
            }
            bytes.append(Fixture.whitespace)
            let rejected = GoalStore(home: home)
            #expect(rejected.issue != nil)
            #expect(throws: Problem.self) {
                _ = try rejected.createCycleDraft(title: "不可覆盖", startDate: start)
            }
            try saveOrdinaryRecords(home: home, start: start)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test("D03 同名目录替换后即使档案字节完全相同，旧窗口也不能写入")
    func changedDirectoryRejectsPinnedRevision() throws {
        try isolated { home, start in
            let manager = FileManager.default
            let store = GoalStore(home: home, clock: { start })
            _ = try store.createCycleDraft(title: "原目录", startDate: start)
            let name = GoalArchivePolicy.file
            let bytes = try Data(contentsOf: home.appendingPathComponent(name))
            let previous = home.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.moveItem(at: home, to: previous)
            try manager.createDirectory(at: home, withIntermediateDirectories: false)
            try LocalArchiveFile<GoalArchivePolicy>(home: home).publish(bytes, replacing: nil)
            let replacement = try GoalArchive(home: home).read()
            try #require(replacement.revisionID == store.generation)
            #expect(throws: Problem.self) {
                _ = try store.createCycleDraft(title: "不能写入的草稿", startDate: start)
            }
            try saveOrdinaryRecords(home: home, start: start)
            for folder in [home, previous] {
                #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == bytes)
            }
        }
    }

    @Test("D04 备份目标不可用时中止备份，原档与修订标识完好")
    func failedBackupPreservesCurrentArchive() throws {
        try isolated { home, start in
            let store = GoalStore(home: home, clock: { start })
            _ = try store.createCycleDraft(title: "升级前状态", startDate: start)
            let archive = GoalArchive(home: home)
            let snapshot = try archive.read()
            let original = home.appendingPathComponent(GoalArchivePolicy.file)
            let before = try Data(contentsOf: original)
            let blocked = home.appendingPathComponent(GoalArchiveUpgradeBackupPolicy.file, isDirectory: true)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            #expect(throws: Problem.self) {
                _ = try archive.createVerifiedUpgradeBackup(checking: snapshot)
            }
            #expect(try Data(contentsOf: original) == before)
            #expect(try archive.read().revisionID == snapshot.revisionID)
            #expect(try FileManager.default.contentsOfDirectory(atPath: blocked.path).isEmpty)
        }
    }

    @Test("D01、D04 双窗口结算在重命名前中断或空间不足，重读无半份结果，成功后旧窗口不得覆写")
    func interruptedSettlementRetryAndStaleWindow() throws {
        try isolated { home, start in
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let store = GoalStore(home: home, clock: { start })
            let cycle = try store.createCycleDraft(title: "本期", startDate: start)
            let goal = try store.addGoal(GoalItem(
                cycleID: cycle.id, title: "按周推进", expectedOutcome: "完成任务",
                acceptanceCriteria: "有完成时间", targetWeek: Fixture.week,
                primaryMetric: GoalMetric(name: "完成项", kind: .count, unit: "项", targetCount: Fixture.labels.count)
            ))
            _ = try store.activateCycle(cycle.id)
            let plans = PlanStore(home: home)
            for label in Fixture.labels {
                let item = PlanItem(title: label, planned: start)
                try plans.save(item, replacing: nil)
                _ = try store.linkTask(item, toGoal: goal.id, isPrimary: true, candidateWeekIndex: Fixture.week)
            }
            let windows = try GoalCycleCalendar.windows(for: cycle)
            let window = try #require(windows.first)
            let initial = try GoalStore.taskSnapshots(
                from: plans.items, preferences: plans.preferences, catalog: nil,
                omniEnabled: false, mountedLibraryIDs: nil, weekWindow: window, now: start
            )
            let drafts = initial.map {
                GoalCommitmentDraftItem(goalID: goal.id, taskID: $0.id, reviewIdentity: $0.reviewIdentity)
            }
            let commitments = try store.confirmCommitments(
                cycleID: cycle.id, weekIndex: Fixture.week, drafts: drafts, tasks: initial
            )
            try #require(commitments.count == Fixture.labels.count)
            let item = try #require(plans.items.first)
            var finished = item
            finished.status = .done
            let completion = try #require(WeekPolicy.calendar.date(byAdding: .day, value: 1, to: start))
            finished.completed = completion
            try plans.save(finished, replacing: item)
            try plans.saveWeek(start: start, notes: Fixture.notes, version: plans.generation)
            let snapshots = try GoalStore.taskSnapshots(
                from: plans.items, preferences: plans.preferences, catalog: nil,
                omniEnabled: false, mountedLibraryIDs: nil, weekWindow: window, now: next
            )
            let file = home.appendingPathComponent(GoalArchivePolicy.file)
            let original = try Data(contentsOf: file)
            let currentRevision = store.generation
            let reader = GoalStore(home: home, clock: { next })
            let contender = GoalStore(home: home, clock: { next })
            let operation = UUID()
            let directory = try FileManager.default.contentsOfDirectory(atPath: home.path).sorted()

            @MainActor func settle(_ owner: GoalStore, note: String, operationID: UUID) throws -> GoalWeekSettlement {
                try owner.settleWeek(
                    cycleID: cycle.id, weekIndex: Fixture.week, tasks: snapshots, reviewNote: note,
                    expectedRevision: currentRevision, operationID: operationID
                )
            }

            reader.beforeCommitHook = { throw CancellationError() }
            #expect(throws: CancellationError.self) {
                _ = try settle(reader, note: Fixture.finalNote, operationID: operation)
            }
            #expect(reader.generation == currentRevision)
            #expect(reader.settlements.isEmpty)
            #expect(try Data(contentsOf: file) == original)

            let retry = GoalStore(home: home, clock: { next })
            try #require(retry.issue == nil && retry.settlements.isEmpty)
            retry.beforeCommitHook = { throw CocoaError(.fileWriteOutOfSpace) }
            #expect(throws: CocoaError.self) {
                _ = try settle(retry, note: Fixture.finalNote, operationID: operation)
            }
            #expect(try Data(contentsOf: file) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted() == directory)
            let restored = GoalStore(home: home, clock: { next })
            try #require(restored.issue == nil && restored.generation == currentRevision)
            #expect(restored.settlements.isEmpty)
            #expect(restored.commitments.map(\.id) == commitments.map(\.id))

            let accepted = try settle(restored, note: Fixture.finalNote, operationID: operation)
            #expect(accepted.fulfilledCount == 1 && accepted.totalCount == commitments.count)
            #expect(throws: Problem.self) {
                _ = try settle(contender, note: "过时窗口", operationID: UUID())
            }
            let reopened = GoalStore(home: home, clock: { next })
            #expect(reopened.settlements == [accepted])
            #expect(reopened.document.lastOperationID == operation)
            #expect(reopened.settlements.first?.reviewNote == Fixture.finalNote)
            #expect(PlanStore(home: home).weeks.first?.notes == Fixture.notes)
        }
    }

    @Test("每周预算先校验上下限和整分钟，再做换算")
    func budgetBounds() throws {
        #expect(try GoalCycleEditorSheet.budgetMinutes(for: " ") == nil)
        #expect(try GoalCycleEditorSheet.budgetMinutes(for: "1.5") == 90)
        #expect(try GoalCycleEditorSheet.budgetMinutes(for: "168") == GoalCyclePolicy.weeklyBudgetMinutesRange.upperBound)
        for text in [String(Int.max), "1e40", "0", "-1", "nan", "0.001", "169"] {
            #expect(throws: GoalCyclePolicy.ValidationError.self) {
                _ = try GoalCycleEditorSheet.budgetMinutes(for: text)
            }
        }
    }

    @Test("模板缩短到八周时保留节点，预约生效和到期均按当前时间读取")
    func scheduledCycleAndShorterDraft() throws {
        try isolated { home, start in
            var instant = start.addingTimeInterval(-3600)
            let store = GoalStore(home: home, clock: { instant })
            let (draft, goal) = try store.createTwelveWeekTemplateDraft(startDate: start)
            var shorter = draft
            shorter.executionWeeks = 8
            try store.updateCycle(shorter, expectedRevision: store.generation)
            let saved = try #require(store.goals.first)
            #expect(saved.targetWeek == 8)
            #expect(saved.milestones.count == goal.milestones.count)
            #expect(saved.primaryMetric.checkWeeks == [4, 8])
            #expect(saved.originalPrimaryMetric.checkWeeks == [4, 8])
            let cycle = try store.activateCycle(draft.id)
            #expect(store.scheduledCycles.map(\.id) == [cycle.id])
            #expect(store.activeCycle == nil)
            let bounds = try GoalCycleCalendar.executionBounds(for: cycle)
            instant = bounds.start
            #expect(store.activeCycle?.id == cycle.id && store.scheduledCycles.isEmpty)
            #expect(throws: GoalCyclePolicy.ValidationError.self) { try store.archiveCycle(cycle.id) }
            instant = bounds.endExclusive
            #expect(store.activeCycle == nil)
            #expect(store.historicalCycles.first?.id == cycle.id)
            try store.archiveCycle(cycle.id)
            #expect(store.cycles.first?.status == .archived)
        }
    }

    @Test("清除外部证据后保留本机承诺，移除阶段证明、得分和修订时的派生数值")
    func mixedSourceCleanup() throws {
        try isolated { home, start in
            var now = start
            let store = GoalStore(home: home, clock: { now })
            let (draft, goal) = try store.createTwelveWeekTemplateDraft(startDate: start)
            let cycle = try store.activateCycle(draft.id)
            let task = GoalTaskSnapshot(id: UUID(), omniEnabled: true)
            let action = GoalCommitmentDraftItem(goalID: goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
                condition: .stageDelivery(criteria: "阶段验收", requiresEvidence: true))
            let created = try store.confirmCommitments(cycleID: cycle.id, weekIndex: Fixture.week, drafts: [action], tasks: [task])
            let item = try #require(created.first)
            now = start.addingTimeInterval(3600)
            try store.recordStageDelivery(commitmentID: item.id, evidence: GoalStageDeliveryEvidence(
                occurredAt: now, recordedAt: now, summary: "外部样本", sourceOrigin: .omniFocus
            ))
            _ = try store.recordObservation(GoalObservation(cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                kind: .deliverable, deliverableKey: "sample", effectiveAt: now, recordedAt: now,
                verdict: .passed, evidenceSummary: "外部样本", sourceOrigin: .omniFocus, remoteSourceID: "sample"))
            var metric = goal.primaryMetric
            metric.targetCount = 4
            now = now.addingTimeInterval(60)
            let revised = try store.adjustGoal(goalID: goal.id, newMetric: metric, reason: "调整交付数量")
            #expect(revised.revisions.last?.observedSummaryAtChange == "1/6")
            now = item.effectiveEnd
            let frozen = try store.settleWeek(cycleID: cycle.id, weekIndex: Fixture.week, tasks: [task], reviewNote: Fixture.finalNote)
            try #require(frozen.fulfilledCount == 1)
            try store.archive.clearRemote(checking: {})
            let read = GoalStore(home: home)
            #expect(read.issue == nil)
            let result = try #require(read.settlements.first)
            #expect(result.totalCount == 1 && result.fulfilledCount == 0)
            #expect(result.records.first?.verdict == .unknown && result.records.first?.evidenceNote.isEmpty == true)
            #expect(result.reviewNote == Fixture.finalNote)
            #expect(result.clearedRemoteEvidence)
            #expect(read.observations.isEmpty)
            #expect(read.goals.first?.revisions.last?.observedSummaryAtChange == GoalCyclePolicy.restrictedSummaryNotice)
            #expect(read.commitments.first?.stageDeliveries.isEmpty == true)
        }
    }
}
