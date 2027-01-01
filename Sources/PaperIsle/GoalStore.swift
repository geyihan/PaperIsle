import Combine
import Foundation
import IsleCore
import IslePlanning
import OSLog

/// Observable coordinator for native goal management.
/// Stored in its own versioned `goals.json` beside `plans.json` so unused or
/// corrupted goal files never block or alter ordinary planner usage (A01 / D03).
@MainActor
final class GoalStore: ObservableObject {
    let home: URL
    let clock: @MainActor () -> Date

    @Published private(set) var document: GoalArchiveDocument
    @Published private(set) var generation: UUID
    @Published private(set) var hasPersistedArchive: Bool
    @Published private(set) var issue: String?
    @Published private(set) var lastSavedAt: Date?
    @Published var pendingReceipt: GoalMultiStepReceipt?
    @Published var pendingTaskGoalID: UUID?
    @Published var taskRecoveryNotice: String?

    // A plan store can be opened independently of the planner window.
    // Register weakly so clearing a remote copy also invalidates every open view.
    private static let openStores = NSHashTable<GoalStore>.weakObjects()

    static func externalDataCleared(in home: URL, succeeded: Bool) {
        for store in openStores.allObjects where store.home.standardizedFileURL.path == home.standardizedFileURL.path {
            if succeeded {
                store.reload()
            } else {
                store.invalidate(GoalCyclePolicy.archiveUnavailable.message)
            }
        }
    }

    private func invalidate(_ message: String) {
        snapshot = nil
        document = GoalArchiveDocument()
        generation = document.revisionID
        pendingReceipt = nil
        pendingTaskGoalID = nil
        issue = message
    }

    private var snapshot: GoalArchive.Snapshot?
    /// Test hook allowing deterministic simulation of disk-full, write interruption,
    /// or cross-file partial failure right before atomic rename (A10 / C09 / D04).
    var beforeCommitHook: (@Sendable () throws -> Void)?

    init(home: URL, clock: @escaping @MainActor () -> Date = { .now }) {
        self.home = home
        self.clock = clock
        let initial = GoalArchiveDocument()
        self.document = initial
        self.generation = initial.revisionID
        self.hasPersistedArchive = false
        reload()
        Self.openStores.add(self)
    }

    var archive: GoalArchive { GoalArchive(home: home) }

    /// Read-only reload. Never creates `goals.json` when absent (A01).
    func reload() {
        do {
            let loaded = try archive.read()
            snapshot = loaded
            document = loaded.document
            generation = loaded.revisionID
            hasPersistedArchive = !loaded.isEmpty
            issue = nil
            restorePendingTaskLinks()
        } catch {
            invalidate((error as? LocalizedError)?.errorDescription ?? GoalCyclePolicy.archiveUnavailable.message)
            GoalArchivePolicy.log.error("GoalStore reload failed, ordinary planner unaffected")
        }
    }

    var cycles: [GoalCycle] { document.cycles }
    var goals: [GoalItem] { document.goals }
    var observations: [GoalObservation] { document.observations }
    var links: [GoalTaskLink] { document.links }
    var commitments: [GoalWeekCommitment] { document.commitments }
    var settlements: [GoalWeekSettlement] { document.settlements }
    var reviews: [GoalCycleReviewRecord] { document.reviews }

    var activeCycle: GoalCycle? {
        let now = clock()
        return cycles.first { $0.effectiveStatus(at: now) == .active }
    }

    var scheduledCycles: [GoalCycle] {
        let now = clock()
        return cycles.filter { $0.effectiveStatus(at: now) == .scheduled }
            .sorted { $0.startWeekKey < $1.startWeekKey }
    }

    var draftCycles: [GoalCycle] {
        cycles.filter { $0.status == .draft }
    }

    var historicalCycles: [GoalCycle] {
        let now = clock()
        return cycles.filter { $0.status == .archived || $0.effectiveStatus(at: now) == .pendingReview }
            .sorted { $0.startWeekKey > $1.startWeekKey }
    }

    func goals(in cycleID: UUID) -> [GoalItem] {
        goals.filter { $0.cycleID == cycleID }.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.createdAt < $1.createdAt
        }
    }

    func links(for cycleID: UUID, activeOnly: Bool = true) -> [GoalTaskLink] {
        links.filter { $0.cycleID == cycleID && (!activeOnly || $0.isActive) }
    }

    func links(forTaskID taskID: UUID, cycleID: UUID? = nil) -> [GoalTaskLink] {
        links.filter { link in
            link.isActive && link.taskID == taskID && (cycleID == nil || link.cycleID == cycleID)
        }
    }

    func primaryGoal(forTaskID taskID: UUID, in cycleID: UUID) -> GoalItem? {
        guard let link = links.first(where: { $0.cycleID == cycleID && $0.taskID == taskID && $0.isActive && $0.isPrimaryGoal }) else {
            return nil
        }
        return goals.first(where: { $0.id == link.goalID })
    }

    func commitments(in cycleID: UUID, weekIndex: Int? = nil) -> [GoalWeekCommitment] {
        commitments.filter { $0.cycleID == cycleID && (weekIndex == nil || $0.weekIndex == weekIndex) }
    }

    func settlement(in cycleID: UUID, weekIndex: Int) -> GoalWeekSettlement? {
        settlements.first { $0.cycleID == cycleID && $0.weekIndex == weekIndex }
    }

    func reviewRecord(for cycleID: UUID) -> GoalCycleReviewRecord? {
        reviews.first { $0.cycleID == cycleID }
    }

    // MARK: - Core Atomic Mutation Pipeline

    @discardableResult
    func mutate(
        expectedRevision: UUID? = nil,
        operationID: UUID = UUID(),
        verifyBeforeCommit: (() throws -> Void)? = nil,
        _ transform: (inout GoalArchiveDocument, Date) throws -> Void
    ) throws -> GoalArchiveDocument {
        guard issue == nil else { throw GoalArchivePolicy.unavailable }
        let baseline = try snapshot ?? archive.read()
        let expected = expectedRevision ?? generation
        guard baseline.revisionID == expected else {
            throw GoalArchivePolicy.stale
        }
        let now = clock()
        var next = baseline.document
        try transform(&next, now)
        try Self.requireUnchangedHistory(from: baseline.document, to: next)
        let hook = beforeCommitHook
        let saved = try archive.publish(
            next,
            expectedRevision: expected,
            operationID: operationID,
            previous: baseline,
            beforeRename: {
                try hook?()
                try verifyBeforeCommit?()
                try Task.checkCancellation()
            }
        )
        snapshot = saved
        document = saved.document
        generation = saved.revisionID
        hasPersistedArchive = !saved.isEmpty
        lastSavedAt = now
        return saved.document
    }

    /// A closed cycle can be used as a template and its review can be exported.
    /// Ordinary edits must never mutate the source cycle or its historical rows.
    private static func requireUnchangedHistory(from original: GoalArchiveDocument, to next: GoalArchiveDocument) throws {
        let closed = Set(original.cycles.lazy.filter { $0.status == .archived }.map(\.id))
        guard !closed.isEmpty else { return }
        func unchanged<Row: Equatable>(_ rows: KeyPath<GoalArchiveDocument, [Row]>, _ key: KeyPath<Row, UUID>) -> Bool {
            original[keyPath: rows].lazy.filter { closed.contains($0[keyPath: key]) }
                .elementsEqual(next[keyPath: rows].lazy.filter { closed.contains($0[keyPath: key]) })
        }
        guard unchanged(\.cycles, \.id), unchanged(\.goals, \.cycleID), unchanged(\.links, \.cycleID),
              unchanged(\.observations, \.cycleID), unchanged(\.commitments, \.cycleID),
              unchanged(\.settlements, \.cycleID) else {
            throw GoalCyclePolicy.ValidationError(field: "历史周期", message: "周期已归档，不能改写历史记录。")
        }
    }

    // MARK: - Phase 1: Cycle Lifecycle & Templates

    @discardableResult
    func createCycleDraft(
        title: String,
        theme: String = "",
        startDate: Date,
        executionWeeks: Int = GoalCyclePolicy.defaultExecutionWeeks,
        reviewWeeks: Int = GoalCyclePolicy.defaultReviewWeeks,
        timeZone: TimeZone = .current,
        visionSummary: String = "",
        visionNoteKey: EntryKey? = nil,
        resourceAssumptions: GoalResourceAssumptions = .init(),
        checkpointWeeks: [Int]? = nil,
        referenceExecutionPercent: Double? = nil,
        sourceCycleID: UUID? = nil
    ) throws -> GoalCycle {
        let startKey = try GoalCycleCalendar.mondayKey(containing: startDate, in: timeZone)
        let cleanTitle = try GoalCyclePolicy.validateSingleLine(title, field: "周期名称", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
        let cleanTheme = try GoalCyclePolicy.validateSingleLine(theme, field: "周期主题", limit: GoalCyclePolicy.maxTheme, allowEmpty: true)
        let checkpoints = checkpointWeeks ?? GoalCyclePolicy.defaultCheckpointWeeks.filter { $0 <= executionWeeks }
        let now = clock()
        let cycle = GoalCycle(
            title: cleanTitle,
            theme: cleanTheme,
            timeZoneID: timeZone.identifier,
            startWeekKey: startKey,
            executionWeeks: executionWeeks,
            reviewWeeks: reviewWeeks,
            status: .draft,
            visionSummary: visionSummary,
            visionNoteKey: visionNoteKey.map(GoalDocumentRef.init),
            resourceAssumptions: resourceAssumptions,
            checkpointWeeks: checkpoints,
            referenceExecutionPercent: referenceExecutionPercent,
            sourceCycleID: sourceCycleID,
            createdAt: now,
            updatedAt: now
        )
        try cycle.validate()
        try mutate { doc, _ in
            doc.cycles.append(cycle)
        }
        return cycle
    }

    /// Creates a 12-week template draft with a starter goal skeleton ready for editing.
    @discardableResult
    func createTwelveWeekTemplateDraft(
        title: String = "12 周目标周期",
        startDate: Date? = nil,
        timeZone: TimeZone = .current
    ) throws -> (cycle: GoalCycle, starterGoal: GoalItem) {
        let start = startDate ?? clock()
        let startKey = try GoalCycleCalendar.mondayKey(containing: start, in: timeZone)
        let now = clock()
        let cycle = GoalCycle(
            title: title,
            theme: "聚焦核心成果，每周核对承诺",
            timeZoneID: timeZone.identifier,
            startWeekKey: startKey,
            executionWeeks: GoalCyclePolicy.defaultExecutionWeeks,
            reviewWeeks: GoalCyclePolicy.defaultReviewWeeks,
            status: .draft,
            checkpointWeeks: GoalCyclePolicy.defaultCheckpointWeeks,
            referenceExecutionPercent: GoalCyclePolicy.optionalExecutionReferencePercent,
            createdAt: now,
            updatedAt: now
        )
        let starter = GoalItem(
            cycleID: cycle.id,
            title: "核心成果目标（请替换为可核验结果）",
            domain: "核心成长",
            sortOrder: 0,
            expectedOutcome: "12 周内交付可独立核验的关键成果",
            acceptanceCriteria: "成果需附带可核查的记录或笔记依据",
            targetWeek: GoalCyclePolicy.defaultExecutionWeeks,
            primaryMetric: GoalMetric(
                name: "已验收成果",
                kind: .count,
                unit: "项",
                required: true,
                targetCount: 6,
                requiresEvidence: true,
                checkWeeks: [4, 8, 12]
            ),
            milestones: [
                GoalMilestone(weekIndex: 4, title: "第 4 周阶段验收", expectedValue: 2, expectedLabel: "累计 2 项"),
                GoalMilestone(weekIndex: 8, title: "第 8 周阶段验收", expectedValue: 4, expectedLabel: "累计 4 项"),
                GoalMilestone(weekIndex: 12, title: "第 12 周终期验收", expectedValue: 6, expectedLabel: "累计 6 项")
            ],
            createdAt: now,
            updatedAt: now
        )
        try mutate { doc, _ in
            doc.cycles.append(cycle)
            doc.goals.append(starter)
        }
        return (cycle, starter)
    }

    func updateCycle(_ updated: GoalCycle, expectedRevision: UUID? = nil) throws {
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.cycles.firstIndex(where: { $0.id == updated.id }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到目标周期。")
            }
            let original = doc.cycles[idx]
            guard original.status != .archived else { throw GoalCyclePolicy.cannotModifyArchived }
            guard original.revision == updated.revision,
                  original.status == updated.status,
                  original.activatedAt == updated.activatedAt,
                  original.endedEarlyAt == updated.endedEarlyAt,
                  original.createdAt == updated.createdAt,
                  original.endReason == updated.endReason,
                  original.clearedRemoteEvidence == updated.clearedRemoteEvidence,
                  original.sourceCycleID == updated.sourceCycleID else { throw GoalArchivePolicy.stale }
            guard original.status == .draft ||
                    (original.timeZoneID == updated.timeZoneID && original.startWeekKey == updated.startWeekKey &&
                     original.executionWeeks == updated.executionWeeks && original.reviewWeeks == updated.reviewWeeks) else {
                throw GoalCyclePolicy.ValidationError(field: "周期日期", message: "启用后不能改写起始周、时区或周期长度。")
            }
            var copy = updated
            if copy.executionWeeks < original.executionWeeks {
                let end = copy.executionWeeks
                guard GoalCyclePolicy.executionWeeksRange.contains(end) else {
                    throw GoalCyclePolicy.ValidationError(field: "周期长度", message: "执行周数超出允许范围。")
                }
                func adjusted(_ weeks: [Int]) -> [Int] {
                    Array(Set(weeks.map { min($0, end) })).sorted()
                }
                copy.checkpointWeeks = adjusted(copy.checkpointWeeks)
                for i in doc.goals.indices where doc.goals[i].cycleID == copy.id {
                    var g = doc.goals[i]
                    g.targetWeek = min(g.targetWeek, end)
                    g.primaryMetric.checkWeeks = adjusted(g.primaryMetric.checkWeeks)
                    g.originalPrimaryMetric.checkWeeks = adjusted(g.originalPrimaryMetric.checkWeeks)
                    for m in g.supplementalMetrics.indices {
                        g.supplementalMetrics[m].checkWeeks = adjusted(g.supplementalMetrics[m].checkWeeks)
                    }
                    for m in g.milestones.indices where g.milestones[m].weekIndex > end {
                        g.milestones[m].weekIndex = end
                    }
                    g.updatedAt = now
                    doc.goals[i] = g
                }
                for i in doc.links.indices where doc.links[i].cycleID == copy.id {
                    if let week = doc.links[i].candidateWeekIndex, week > end { doc.links[i].candidateWeekIndex = end }
                }
            }
            copy.updatedAt = now
            copy.revision += 1
            try copy.validate()
            doc.cycles[idx] = copy
        }
    }

    func duplicateDraftCycle(_ cycleID: UUID) throws -> GoalCycle {
        guard let source = cycles.first(where: { $0.id == cycleID }) else {
            throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到要复制的周期草稿。")
        }
        let now = clock()
        let copyCycle = GoalCycle(
            title: "\(source.title)（副本）",
            theme: source.theme,
            timeZoneID: source.timeZoneID,
            startWeekKey: source.startWeekKey,
            executionWeeks: source.executionWeeks,
            reviewWeeks: source.reviewWeeks,
            status: .draft,
            visionSummary: source.visionSummary,
            visionNoteKey: source.visionNoteKey,
            resourceAssumptions: source.resourceAssumptions,
            checkpointWeeks: source.checkpointWeeks,
            referenceExecutionPercent: source.referenceExecutionPercent,
            sourceCycleID: source.id,
            createdAt: now,
            updatedAt: now
        )
        let copiedGoals = goals(in: cycleID).map { g in
            GoalItem(
                cycleID: copyCycle.id,
                title: g.title,
                domain: g.domain,
                sortOrder: g.sortOrder,
                expectedOutcome: g.expectedOutcome,
                acceptanceCriteria: g.acceptanceCriteria,
                description: g.description,
                targetWeek: g.targetWeek,
                motivation: g.motivation,
                willingInvestment: g.willingInvestment,
                tradeoffs: g.tradeoffs,
                primaryMetric: g.primaryMetric,
                supplementalMetrics: g.supplementalMetrics,
                milestones: g.milestones.map {
                    GoalMilestone(weekIndex: $0.weekIndex, title: $0.title, expectedValue: $0.expectedValue,
                                  expectedLabel: $0.expectedLabel, acceptanceCriteria: $0.acceptanceCriteria,
                                  required: $0.required)
                },
                dependenciesNote: g.dependenciesNote,
                blockerNote: g.blockerNote,
                contingencyNote: g.contingencyNote,
                materialKeys: g.materialKeys,
                linkedProjectIDs: g.linkedProjectIDs,
                createdAt: now,
                updatedAt: now
            )
        }
        try mutate { doc, _ in
            doc.cycles.append(copyCycle)
            doc.goals.append(contentsOf: copiedGoals)
        }
        return copyCycle
    }

    private func checkPendingLinks(for cycleID: UUID) throws {
        if try GoalTaskLinkJournal(home: home).read()?.cycleID == cycleID {
            throw GoalCyclePolicy.ValidationError(field: "关联任务", message: "请先在目标详情重试或放弃待处理的任务关联。")
        }
    }

    func deleteDraftCycle(_ cycleID: UUID) throws {
        try checkPendingLinks(for: cycleID)
        try mutate(verifyBeforeCommit: { try self.checkPendingLinks(for: cycleID) }) { doc, _ in
            guard let idx = doc.cycles.firstIndex(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到周期草稿。")
            }
            guard doc.cycles[idx].status == .draft else {
                throw GoalCyclePolicy.ValidationError(field: "周期状态", message: "只能放弃草稿周期；已启用周期请使用提前结束。")
            }
            doc.cycles.remove(at: idx)
            doc.goals.removeAll { $0.cycleID == cycleID }
            doc.links.removeAll { $0.cycleID == cycleID }
            doc.observations.removeAll { $0.cycleID == cycleID }
            doc.reviews.removeAll { $0.cycleID == cycleID }
        }
    }

    /// Activates a draft cycle: requires >= 1 valid goal, rejects overlapping active/scheduled cycles,
    /// sets `.scheduled` for future start weeks or `.active` with real `activatedAt` for current weeks (A04 / B03).
    @discardableResult
    func activateCycle(_ cycleID: UUID, expectedRevision: UUID? = nil) throws -> GoalCycle {
        var activatedResult: GoalCycle?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.cycles.firstIndex(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到要启用的周期。")
            }
            var cycle = doc.cycles[idx]
            guard cycle.status == .draft else {
                throw GoalCyclePolicy.ValidationError(field: "周期状态", message: "只有草稿周期可以启用。")
            }
            let cycleGoals = doc.goals.filter { $0.cycleID == cycleID }
            guard !cycleGoals.isEmpty else { throw GoalCyclePolicy.requiresValidGoal }
            for g in cycleGoals { try g.validate(executionWeeks: cycle.executionWeeks) }

            let bounds = try GoalCycleCalendar.executionBounds(for: cycle)
            guard now < bounds.endExclusive else {
                throw GoalCyclePolicy.ValidationError(field: "开始周", message: "该周期的执行区间已全部过去，请选择本周或未来周作为开始周。")
            }
            cycle.status = now < bounds.start ? .scheduled : .active
            cycle.activatedAt = now
            cycle.updatedAt = now
            cycle.revision += 1

            // Validate single-active overlap rule explicitly against existing active/scheduled cycles.
            for other in doc.cycles where other.id != cycle.id && other.status.occupiesPrimarySlot {
                if try GoalCycleCalendar.executionIntervalsOverlap(cycle, other) {
                    throw GoalCyclePolicy.activeOverlap
                }
            }
            doc.cycles[idx] = cycle
            activatedResult = cycle
        }
        return activatedResult!
    }

    func endCycleEarly(_ cycleID: UUID, reason: String, expectedRevision: UUID? = nil) throws {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "提前结束原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.cycles.firstIndex(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到目标周期。")
            }
            guard [.active, .scheduled].contains(doc.cycles[idx].effectiveStatus(at: now)) else {
                throw GoalCyclePolicy.ValidationError(field: "周期状态", message: "仅执行中或待开始的周期可提前结束。")
            }
            doc.cycles[idx].status = .pendingReview
            doc.cycles[idx].endedEarlyAt = now
            doc.cycles[idx].endReason = cleanReason
            doc.cycles[idx].updatedAt = now
            doc.cycles[idx].revision += 1
        }
    }

    func archiveCycle(_ cycleID: UUID, expectedRevision: UUID? = nil) throws {
        try checkPendingLinks(for: cycleID)
        try mutate(expectedRevision: expectedRevision, verifyBeforeCommit: {
            try self.checkPendingLinks(for: cycleID)
        }) { doc, now in
            guard let idx = doc.cycles.firstIndex(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到要归档的周期。")
            }
            let current = doc.cycles[idx].effectiveStatus(at: now)
            guard current == .pendingReview else {
                throw GoalCyclePolicy.ValidationError(field: "周期状态", message: "当前周期状态不能归档。")
            }
            doc.cycles[idx].status = .archived
            doc.cycles[idx].updatedAt = now
            doc.cycles[idx].revision += 1
            if let rIdx = doc.reviews.firstIndex(where: { $0.cycleID == cycleID }) {
                doc.reviews[rIdx].archivedAt = now
                doc.reviews[rIdx].updatedAt = now
                doc.reviews[rIdx].version += 1
            } else {
                doc.reviews.append(GoalCycleReviewRecord(cycleID: cycleID, updatedAt: now, archivedAt: now))
            }
        }
    }

    // MARK: - Phase 1 & 4: Goal CRUD, Adjustments, Pause / Achieve / Terminate

    @discardableResult
    func addGoal(_ goal: GoalItem, expectedRevision: UUID? = nil) throws -> GoalItem {
        var copy = goal
        let now = clock()
        copy.createdAt = now
        copy.updatedAt = now
        try mutate(expectedRevision: expectedRevision) { doc, _ in
            guard let cycle = doc.cycles.first(where: { $0.id == copy.cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "目标所属周期不存在。")
            }
            guard cycle.status != .archived else { throw GoalCyclePolicy.cannotModifyArchived }
            try copy.validate(executionWeeks: cycle.executionWeeks)
            doc.goals.append(copy)
        }
        return copy
    }

    func updateGoal(_ updated: GoalItem, expectedRevision: UUID? = nil) throws {
        var copy = updated
        copy.updatedAt = clock()
        try mutate(expectedRevision: expectedRevision) { doc, _ in
            guard let idx = doc.goals.firstIndex(where: { $0.id == copy.id }),
                  let cycle = doc.cycles.first(where: { $0.id == copy.cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标", message: "找不到要更新的目标。")
            }
            guard cycle.status != .archived else { throw GoalCyclePolicy.cannotModifyArchived }
            let previous = doc.goals[idx]
            guard previous.cycleID == copy.cycleID, previous.createdAt == copy.createdAt,
                  previous.version == copy.version, previous.revisions == copy.revisions,
                  previous.status == copy.status, previous.statusReason == copy.statusReason,
                  previous.statusChangedAt == copy.statusChangedAt else { throw GoalArchivePolicy.stale }
            if cycle.status == .draft && previous.revisions.isEmpty {
                copy.originalPrimaryMetric = copy.primaryMetric
            } else {
                guard previous.primaryMetric == copy.primaryMetric,
                      previous.originalPrimaryMetric == copy.originalPrimaryMetric,
                      previous.acceptanceCriteria == copy.acceptanceCriteria,
                      previous.supplementalMetrics == copy.supplementalMetrics else {
                    throw GoalCyclePolicy.ValidationError(field: "验收条件", message: "请使用调整目标，记录本次变更的原因。")
                }
            }
            try copy.validate(executionWeeks: cycle.executionWeeks)
            doc.goals[idx] = copy
        }
    }

    /// Auditable adjustment of a goal's primary metric or acceptance criteria (C06 / Section 11).
    /// Retains original metric, change timestamp, reason, observed snapshot, and unit compatibility flag.
    @discardableResult
    func adjustGoal(
        goalID: UUID,
        newMetric: GoalMetric,
        newAcceptanceCriteria: String? = nil,
        reason: String,
        expectedRevision: UUID? = nil
    ) throws -> GoalItem {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "调整理由", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        var result: GoalItem?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.goals.firstIndex(where: { $0.id == goalID }),
                  let cycle = doc.cycles.first(where: { $0.id == doc.goals[idx].cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标", message: "找不到要调整的目标。")
            }
            guard cycle.status != .archived else { throw GoalCyclePolicy.cannotModifyArchived }
            var goal = doc.goals[idx]
            try newMetric.validate(executionWeeks: cycle.executionWeeks)
            let nextCriteria = try GoalCyclePolicy.validateMultiLine(
                newAcceptanceCriteria ?? goal.acceptanceCriteria,
                field: "验收条件", limit: GoalCyclePolicy.maxNote, allowEmpty: false
            )
            let currentWeek = try GoalCycleCalendar.weekIndex(containing: now, in: cycle)
            let currentEval = try GoalMetricEngine.evaluate(
                goal: goal, observations: doc.observations, cycle: cycle,
                currentWeekIndex: currentWeek, now: now
            )
            let incompatible = !GoalMetricEngine.areUnitsCompatible(goal.primaryMetric, newMetric)
            let nextVersion = goal.version + 1
            let rev = GoalRevision(
                version: nextVersion,
                changedAt: now,
                reason: cleanReason,
                previousMetric: goal.primaryMetric,
                newMetric: newMetric,
                previousAcceptanceCriteria: goal.acceptanceCriteria,
                newAcceptanceCriteria: nextCriteria,
                observedSummaryAtChange: currentEval.primary.primaryDisplay,
                unitIncompatible: incompatible
            )
            goal.primaryMetric = newMetric
            goal.acceptanceCriteria = nextCriteria
            goal.version = nextVersion
            goal.revisions.append(rev)
            goal.updatedAt = now
            try goal.validate(executionWeeks: cycle.executionWeeks)
            doc.goals[idx] = goal
            result = goal
        }
        return result!
    }

    /// Transitions a goal to `.paused`, `.active` (resume), `.achieved`, or `.terminated`.
    /// NEVER deletes or cancels any PlanItem or project; optionally unlinks chosen tasks when terminating/achieving (C06).
    func setGoalStatus(
        goalID: UUID,
        status: GoalStatus,
        reason: String,
        unlinkTaskIDs: Set<UUID> = [],
        expectedRevision: UUID? = nil
    ) throws {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "状态变更说明", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.goals.firstIndex(where: { $0.id == goalID }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标", message: "找不到目标。")
            }
            doc.goals[idx].status = status
            doc.goals[idx].statusChangedAt = now
            doc.goals[idx].statusReason = cleanReason
            doc.goals[idx].updatedAt = now
            if !unlinkTaskIDs.isEmpty {
                for lIdx in doc.links.indices where doc.links[lIdx].goalID == goalID &&
                    doc.links[lIdx].isActive && unlinkTaskIDs.contains(doc.links[lIdx].taskID) {
                    doc.links[lIdx].unlinkedAt = now
                }
            }
        }
    }

    // MARK: - Phase 1 & 4: Observations, Evidence & Milestones

    @discardableResult
    func recordObservation(
        _ observation: GoalObservation,
        expectedRevision: UUID? = nil
    ) throws -> (saved: GoalObservation, deduplicated: Bool) {
        var outcome: (GoalObservation, Bool)?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let goal = doc.goals.first(where: { $0.id == observation.goalID }),
                  let cycle = doc.cycles.first(where: { $0.id == goal.cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标", message: "观测引用的目标或周期不存在。")
            }
            guard observation.cycleID == goal.cycleID, let metric = goal.metric(for: observation) else {
                throw GoalCyclePolicy.ValidationError(field: "指标", message: "找不到对应的验收指标。")
            }
            let prepared = try GoalMetricEngine.prepareObservation(
                observation, for: goal, metric: metric, cycle: cycle,
                existing: doc.observations, now: now
            )
            doc.observations = prepared.updatedList
            outcome = (prepared.saved, prepared.deduplicated)
        }
        return outcome!
    }

    @discardableResult
    func correctObservation(
        observationID: UUID,
        newVerdict: GoalVerdict,
        newValue: Double? = nil,
        newCount: Int? = nil,
        reason: String,
        expectedRevision: UUID? = nil
    ) throws -> GoalObservation {
        var saved: GoalObservation?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let obs = doc.observations.first(where: { $0.id == observationID }),
                  let goal = doc.goals.first(where: { $0.id == obs.goalID }),
                  let metric = goal.metric(for: obs) else {
                throw GoalCyclePolicy.ValidationError(field: "观测记录", message: "找不到要更正的观测记录。")
            }
            let corrected = try GoalMetricEngine.correctObservation(
                id: observationID, in: doc.observations, newVerdict: newVerdict,
                newValue: newValue, newCount: newCount, reason: reason, at: now, metric: metric
            )
            doc.observations = corrected.updatedList
            saved = corrected.saved
        }
        return saved!
    }

    func updateMilestoneVerdict(
        goalID: UUID,
        milestoneID: UUID,
        verdict: GoalVerdict,
        evidenceSummary: String = "",
        evidenceDocumentKey: EntryKey? = nil,
        expectedRevision: UUID? = nil
    ) throws {
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let gIdx = doc.goals.firstIndex(where: { $0.id == goalID }),
                  let mIdx = doc.goals[gIdx].milestones.firstIndex(where: { $0.id == milestoneID }) else {
                throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "找不到目标里程碑。")
            }
            if verdict == .passed, doc.goals[gIdx].primaryMetric.requiresEvidence,
               evidenceDocumentKey == nil, evidenceSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GoalCyclePolicy.ValidationError(field: "验收依据", message: "此里程碑需要验收说明或资料后才能通过。")
            }
            doc.goals[gIdx].milestones[mIdx].verdict = verdict
            doc.goals[gIdx].milestones[mIdx].verifiedAt = verdict == .passed ? now : nil
            doc.goals[gIdx].milestones[mIdx].evidenceSummary = evidenceSummary
            doc.goals[gIdx].milestones[mIdx].evidenceDocumentKey = evidenceDocumentKey.map(GoalDocumentRef.init)
            doc.goals[gIdx].updatedAt = now
        }
    }

    // MARK: - Phase 2: Project & Task Links, Candidate Weeks, Multi-Step Creation

    func setProjectLink(projectID: String, onGoal goalID: UUID, linked: Bool, expectedRevision: UUID? = nil) throws {
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.goals.firstIndex(where: { $0.id == goalID }) else {
                throw GoalCyclePolicy.ValidationError(field: "目标", message: "找不到目标。")
            }
            if linked {
                if !doc.goals[idx].linkedProjectIDs.contains(projectID) {
                    doc.goals[idx].linkedProjectIDs.append(projectID)
                }
            } else {
                doc.goals[idx].linkedProjectIDs.removeAll { $0 == projectID }
            }
            doc.goals[idx].updatedAt = now
        }
    }

    /// Links an existing `PlanItem` to a goal. Enforces at most one primary goal
    /// per task in a cycle (A08) so effort is attributed without double-counting.
    @discardableResult
    func linkTask(
        _ item: PlanItem,
        toGoal goalID: UUID,
        isPrimary: Bool,
        candidateWeekIndex: Int? = nil,
        milestoneID: UUID? = nil,
        sourceDocumentKey: EntryKey? = nil,
        sourceLine: Int? = nil,
        isKeyAction: Bool = true,
        expectedRevision: UUID? = nil
    ) throws -> GoalTaskLink {
        var savedLink: GoalTaskLink?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let goal = doc.goals.first(where: { $0.id == goalID }),
                  doc.cycles.contains(where: { $0.id == goal.cycleID && $0.status != .archived }) else {
                throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "目标不存在或周期已归档。")
            }
            savedLink = try Self.applyTaskLink(item, toGoal: goalID, isPrimary: isPrimary,
                candidateWeekIndex: candidateWeekIndex, milestoneID: milestoneID,
                sourceDocumentKey: sourceDocumentKey, sourceLine: sourceLine,
                isKeyAction: isKeyAction, in: &doc, at: now)
        }
        guard let savedLink else { throw GoalArchivePolicy.stale }
        return savedLink
    }

    func setPrimaryGoal(for item: PlanItem, cycleID: UUID, goalID: UUID?, expectedRevision: UUID?) throws {
        if let goalID {
            guard goals.contains(where: { $0.id == goalID && $0.cycleID == cycleID }) else { throw GoalArchivePolicy.stale }
            try linkTask(item, toGoal: goalID, isPrimary: true, expectedRevision: expectedRevision)
        } else if let current = links.first(where: {
            $0.isPrimaryGoal && $0.isActive && $0.cycleID == cycleID &&
            $0.origin == Self.sourceOrigin(for: item.origin) && $0.reviewIdentity == item.reviewIdentity
        }) {
            try unlinkTask(linkID: current.id, expectedRevision: expectedRevision)
        } else if let expectedRevision, expectedRevision != generation {
            throw GoalArchivePolicy.stale
        }
    }

    /// Unlinks a task from a goal while keeping the original `PlanItem` completely intact.
    func unlinkTask(linkID: UUID, expectedRevision: UUID? = nil) throws {
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.links.firstIndex(where: { $0.id == linkID && $0.isActive }) else { return }
            doc.links[idx].unlinkedAt = now
        }
    }

    /// Moves a linked action to a candidate roadmap week (`1...executionWeeks` or `nil`)
    /// without altering the task's calendar schedule or due date (Section 07).
    func setCandidateWeek(linkID: UUID, weekIndex: Int?, expectedRevision: UUID? = nil) throws {
        try mutate(expectedRevision: expectedRevision) { doc, _ in
            guard let idx = doc.links.firstIndex(where: { $0.id == linkID && $0.isActive }),
                  let cycle = doc.cycles.first(where: { $0.id == doc.links[idx].cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "找不到关联记录。")
            }
            if let weekIndex {
                guard (1...cycle.executionWeeks).contains(weekIndex) else {
                    throw GoalCyclePolicy.ValidationError(field: "候选周", message: "候选周超出周期执行周范围。")
                }
            }
            doc.links[idx].candidateWeekIndex = weekIndex
        }
    }

    // MARK: - Phase 2 & 4: Weekly Commitments & Settlement

    private static func indexedTasks(_ tasks: [GoalTaskSnapshot]) throws -> [UUID: GoalTaskSnapshot] {
        var byID = [UUID: GoalTaskSnapshot]()
        for task in tasks {
            guard byID.updateValue(task, forKey: task.id) == nil else {
                throw GoalCyclePolicy.ValidationError(field: "任务快照", message: "任务标识重复，请刷新后再确认。")
            }
        }
        return byID
    }

    @discardableResult
    func confirmCommitments(
        cycleID: UUID,
        weekIndex: Int,
        drafts: [GoalCommitmentDraftItem],
        tasks: [GoalTaskSnapshot],
        isExtraAddition: Bool = false,
        expectedRevision: UUID? = nil,
        operationID: UUID = UUID()
    ) throws -> [GoalWeekCommitment] {
        var created = [GoalWeekCommitment]()
        try mutate(expectedRevision: expectedRevision, operationID: operationID) { doc, now in
            guard let cycle = doc.cycles.first(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到目标周期。")
            }
            guard [.active, .scheduled].contains(cycle.effectiveStatus(at: now)),
                  !doc.settlements.contains(where: { $0.cycleID == cycleID && $0.weekIndex == weekIndex }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期状态", message: "仅执行中或待开始的周期可确认周承诺。")
            }
            let goalsByID = Dictionary(uniqueKeysWithValues: doc.goals.filter { $0.cycleID == cycleID }.map { ($0.id, $0) })
            let tasksByID = try Self.indexedTasks(tasks)
            let built = try GoalSettlementEngine.buildCommitments(
                cycle: cycle,
                weekIndex: weekIndex,
                drafts: drafts,
                existingCommitments: doc.commitments,
                goalsByID: goalsByID,
                tasksByID: tasksByID,
                confirmedAt: now,
                isExtraAddition: isExtraAddition
            )
            doc.commitments.append(contentsOf: built)
            created = built
        }
        return created
    }

    /// Records a mid-week direction change without erasing the original commitment from the denominator.
    @discardableResult
    func replaceCommitmentMidWeek(
        originalCommitmentID: UUID,
        replacementDraft: GoalCommitmentDraftItem?,
        reason: String,
        tasks: [GoalTaskSnapshot],
        expectedRevision: UUID? = nil
    ) throws -> GoalWeekCommitment? {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "调整原因", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        var added: GoalWeekCommitment?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.commitments.firstIndex(where: { $0.id == originalCommitmentID }),
                  let cycle = doc.cycles.first(where: { $0.id == doc.commitments[idx].cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "找不到原承诺记录。")
            }
            let original = doc.commitments[idx]
            guard cycle.effectiveStatus(at: now) == .active, original.status == .active,
                  original.effectiveStart <= now, now < original.effectiveEnd,
                  !doc.settlements.contains(where: { $0.cycleID == cycle.id && $0.weekIndex == original.weekIndex }),
                  tasks.contains(where: {
                      $0.reviewIdentity == original.reviewIdentity && $0.origin == original.origin &&
                      $0.isVisibleInCurrentScope && !$0.isRestrictedByScope && !$0.isMissing
                  }) else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "原承诺无法核对、已变更或已截止，请刷新后核对。")
            }
            doc.commitments[idx].status = .replaced
            doc.commitments[idx].adjustmentReason = cleanReason
            doc.commitments[idx].version += 1

            if let replacementDraft {
                let goalsByID = Dictionary(uniqueKeysWithValues: doc.goals.filter { $0.cycleID == cycle.id }.map { ($0.id, $0) })
                let tasksByID = try Self.indexedTasks(tasks)
                let extra = try GoalSettlementEngine.buildCommitments(
                    cycle: cycle,
                    weekIndex: doc.commitments[idx].weekIndex,
                    drafts: [replacementDraft],
                    existingCommitments: doc.commitments,
                    goalsByID: goalsByID,
                    tasksByID: tasksByID,
                    confirmedAt: now,
                    isExtraAddition: true
                )
                if let first = extra.first {
                    doc.commitments[idx].replacedByCommitmentID = first.id
                    doc.commitments.append(first)
                    added = first
                }
            }
        }
        return added
    }

    func recordStageDelivery(
        commitmentID: UUID,
        evidence: GoalStageDeliveryEvidence,
        expectedRevision: UUID? = nil
    ) throws {
        try evidence.validate()
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let idx = doc.commitments.firstIndex(where: { $0.id == commitmentID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周承诺", message: "找不到对应的周承诺。")
            }
            let item = doc.commitments[idx]
            guard case .stageDelivery = item.condition, item.status == .active,
                  let cycle = doc.cycles.first(where: { $0.id == item.cycleID }),
                  cycle.status != .archived, item.effectiveStart <= evidence.occurredAt,
                  evidence.occurredAt < min(item.effectiveEnd, cycle.endedEarlyAt ?? item.effectiveEnd),
                  evidence.occurredAt <= evidence.recordedAt, evidence.recordedAt <= now,
                  !item.stageDeliveries.contains(where: { $0.id == evidence.id }),
                  !doc.settlements.contains(where: { $0.cycleID == item.cycleID && $0.weekIndex == item.weekIndex }) else {
                throw GoalCyclePolicy.ValidationError(field: "阶段交付", message: "请核对承诺类型、有效时段和结算状态。")
            }
            doc.commitments[idx].stageDeliveries.append(evidence)
            doc.commitments[idx].version += 1
        }
    }

    @discardableResult
    func settleWeek(
        cycleID: UUID,
        weekIndex: Int,
        tasks: [GoalTaskSnapshot],
        decisions: [GoalReviewDecision] = [],
        reviewNote: String = "",
        manualOverrides: [UUID: (verdict: GoalSettlementVerdict, reason: String)] = [:],
        expectedRevision: UUID? = nil,
        operationID: UUID = UUID()
    ) throws -> GoalWeekSettlement {
        var settledResult: GoalWeekSettlement?
        try mutate(expectedRevision: expectedRevision, operationID: operationID) { doc, now in
            guard let cycle = doc.cycles.first(where: { $0.id == cycleID }) else {
                throw GoalCyclePolicy.ValidationError(field: "周期", message: "找不到目标周期。")
            }
            guard !doc.settlements.contains(where: { $0.cycleID == cycleID && $0.weekIndex == weekIndex }) else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "第 \(weekIndex) 周已完成结算，请使用追加修订而非重复结算。")
            }
            guard [.active, .pendingReview].contains(cycle.effectiveStatus(at: now)) else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "该周期尚未开始或已归档。")
            }
            _ = try Self.indexedTasks(tasks)
            let settlement = try GoalSettlementEngine.createSettlement(
                cycle: cycle,
                weekIndex: weekIndex,
                commitments: doc.commitments,
                tasks: tasks,
                decisions: decisions,
                reviewNote: reviewNote,
                manualOverrides: manualOverrides,
                settledAt: now
            )
            doc.settlements.append(settlement)
            settledResult = settlement
        }
        return settledResult!
    }

    @discardableResult
    func reviseWeekSettlement(
        cycleID: UUID,
        weekIndex: Int,
        commitmentID: UUID,
        newVerdict: GoalSettlementVerdict,
        reason: String,
        expectedRevision: UUID? = nil
    ) throws -> GoalWeekSettlement {
        var updated: GoalWeekSettlement?
        try mutate(expectedRevision: expectedRevision) { doc, now in
            guard let cycle = doc.cycles.first(where: { $0.id == cycleID }),
                  let sIdx = doc.settlements.firstIndex(where: { $0.cycleID == cycleID && $0.weekIndex == weekIndex }) else {
                throw GoalCyclePolicy.ValidationError(field: "周结算", message: "找不到要修订的周结算记录。")
            }
            let next = try GoalSettlementEngine.reviseSettlement(
                doc.settlements[sIdx],
                commitmentID: commitmentID,
                newVerdict: newVerdict,
                reason: reason,
                revisedAt: now,
                cycle: cycle
            )
            doc.settlements[sIdx] = next
            updated = next
        }
        return updated!
    }

    // MARK: - Scope-Aware Task Snapshot Builder (Section 14 / D05 / D06)

    nonisolated static func sourceOrigin(for origin: PlanOrigin) -> GoalSourceOrigin {
        switch origin {
        case .local: .local
        case .markdown: .markdown
        case .omniFocus: .omniFocus
        }
    }

    /// Converts live `PlanStore` items into scope-checked `GoalTaskSnapshot`s
    /// for a given cycle week window, respecting `PlanWorkScope`, `omniEnabled`,
    /// mounted libraries, and split work-log intervals.
    nonisolated static func taskSnapshots(
        from items: [PlanItem],
        preferences: PlanPreferences,
        catalog: OmniCatalog?,
        omniEnabled: Bool,
        mountedLibraryIDs: Set<UUID>?,
        weekWindow: GoalWeekWindow?,
        now: Date
    ) throws -> [GoalTaskSnapshot] {
        let effectiveCatalog = omniEnabled ? catalog : nil
        let workResolution = try preferences.workScope.resolve(catalog: effectiveCatalog)
        let interval = weekWindow.map { DateInterval(start: $0.start, end: $0.endExclusive) }

        return items.map { item in
            let origin = sourceOrigin(for: item.origin)
            let restricted = !GoalTaskAccess.allows(item, scope: workResolution, omniEnabled: omniEnabled,
                                                    mountedLibraryIDs: mountedLibraryIDs)

            var actualSeconds = 0
            var scheduledMinutes = 0
            var moveCount = 0
            if let interval, !restricted {
                actualSeconds = item.workLog?.seconds(in: interval) ?? 0
                if let parts = item.scheduleParts {
                    for part in parts where part.day >= interval.start && part.day < interval.end {
                        scheduledMinutes += part.minutes
                    }
                } else if let planned = item.planned, planned >= interval.start && planned < interval.end {
                    scheduledMinutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: effectiveCatalog) ?? 0
                }
                moveCount = item.moves.filter { $0.from != nil && $0.at >= interval.start && $0.at < interval.end && $0.at <= now }.count
            }

            return GoalTaskSnapshot(
                id: item.id,
                reviewIdentity: item.reviewIdentity,
                origin: origin,
                remoteID: item.remoteID,
                isCompleted: item.status == .done,
                isCancelled: item.status == .cancelled,
                isMissing: item.missing,
                isExtra: item.extra,
                completedAt: item.completed,
                plannedDay: item.planned,
                parentTaskID: item.localParentID,
                repeatSeriesID: item.localRepeat?.seriesID,
                repeatSkipped: item.localRepeat?.skipped == true,
                isVisibleInCurrentScope: !restricted,
                isRestrictedByScope: restricted,
                hasScheduleParts: item.scheduleParts != nil,
                estimatedMinutes: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: effectiveCatalog),
                scheduledMinutesInWeek: scheduledMinutes,
                actualSecondsInWeek: actualSeconds,
                moveEventsInWeek: moveCount,
                projectID: item.project?.id,
                workSessions: !restricted && actualSeconds > 0 ? item.workLog?.sessions.map {
                    $0.spans.map { DateInterval(start: $0.start, end: $0.end) }
                } ?? [] : [],
                mountedLibraryIDs: mountedLibraryIDs,
                omniEnabled: omniEnabled
            )
        }
    }
}
