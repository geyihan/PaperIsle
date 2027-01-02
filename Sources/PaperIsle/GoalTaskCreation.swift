import Foundation
import IsleCore
import IslePlanning
import OSLog

extension GoalStore {
    /// One implementation for direct, recovered, batched and inherited links.
    /// A change of ownership closes the old interval rather than rewriting it.
    @discardableResult
    nonisolated static func applyTaskLink(
        _ item: PlanItem, toGoal goalID: UUID, isPrimary: Bool, candidateWeekIndex: Int? = nil,
        milestoneID: UUID? = nil, sourceDocumentKey: EntryKey? = nil, sourceLine: Int? = nil,
        isKeyAction: Bool = true, in doc: inout GoalArchiveDocument, at now: Date
    ) throws -> GoalTaskLink {
        guard let goal = doc.goals.first(where: { $0.id == goalID }),
              let cycle = doc.cycles.first(where: { $0.id == goal.cycleID }),
              cycle.status != .archived, goal.status == .active, !item.missing else {
            throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "目标不可编辑或原任务已不可用。")
        }
        guard milestoneID.map({ id in goal.milestones.contains { $0.id == id } }) ?? true,
              sourceLine.map({ $0 > .zero }) ?? true else {
            throw GoalCyclePolicy.ValidationError(field: "任务关联", message: "里程碑或原文位置无效。")
        }
        let origin = sourceOrigin(for: item.origin)
        let matches = doc.links.indices.filter { i in
            let link = doc.links[i]
            return link.isActive && link.cycleID == cycle.id && link.origin == origin &&
                link.reviewIdentity == item.reviewIdentity
        }
        let current = matches.first { doc.links[$0].goalID == goalID }
        let prior = current.map { doc.links[$0] }
        let other = matches.first { doc.links[$0].goalID != goalID && doc.links[$0].isPrimaryGoal }
        let primary = isPrimary || (current == nil && other == nil)
        if isPrimary, let other {
            let old = doc.links[other]
            guard old.linkedAt <= now else { throw GoalArchivePolicy.stale }
            doc.links[other].unlinkedAt = now
            doc.links.append(GoalTaskLink(
                cycleID: old.cycleID, goalID: old.goalID, taskID: old.taskID, reviewIdentity: old.reviewIdentity,
                origin: old.origin, remoteID: old.remoteID, isPrimaryGoal: false,
                candidateWeekIndex: old.candidateWeekIndex, milestoneID: old.milestoneID, linkedAt: now,
                sourceDocumentKey: old.sourceDocumentKey, sourceLine: old.sourceLine, isKeyAction: old.isKeyAction,
                countsAsOutcome: old.countsAsOutcome
            ))
        }
        let sameRole = prior?.isPrimaryGoal == primary
        let link = GoalTaskLink(
            id: sameRole ? prior?.id ?? UUID() : UUID(),
            cycleID: cycle.id, goalID: goalID, taskID: item.id, reviewIdentity: item.reviewIdentity,
            origin: origin, remoteID: item.remoteID, isPrimaryGoal: primary,
            candidateWeekIndex: candidateWeekIndex ?? prior?.candidateWeekIndex,
            milestoneID: milestoneID ?? prior?.milestoneID,
            linkedAt: sameRole ? prior?.linkedAt ?? now : now,
            sourceDocumentKey: sourceDocumentKey.map(GoalDocumentRef.init) ?? prior?.sourceDocumentKey ?? item.key.map(GoalDocumentRef.init),
            sourceLine: sourceLine ?? prior?.sourceLine, isKeyAction: isKeyAction,
            countsAsOutcome: prior?.countsAsOutcome
        )
        try link.validate(executionWeeks: cycle.executionWeeks)
        if let current, sameRole {
            doc.links[current] = link
        } else {
            if let current {
                guard doc.links[current].linkedAt <= now else { throw GoalArchivePolicy.stale }
                doc.links[current].unlinkedAt = now
            }
            doc.links.append(link)
        }
        return link
    }

    private var linkJournal: GoalTaskLinkJournal { .init(home: home) }

    private func showPending(_ pending: GoalPendingTaskLinks?) {
        pendingTaskGoalID = pending?.goalID
        pendingReceipt = pending?.receipt(message: GoalTaskLinkJournal.retry)
    }

    /// A crash can leave a prepared record before the plan swap or after the
    /// goal swap. Resolve those cases from durable identities, never from text.
    func restorePendingTaskLinks() {
        showPending(nil)
        taskRecoveryNotice = nil
        do {
            guard let pending = try linkJournal.read() else { return }
            guard hasPersistedArchive else { throw GoalArchivePolicy.unavailable }
            if !goals.contains(where: { $0.id == pending.goalID && $0.cycleID == pending.cycleID }) {
                let expected = generation
                try linkJournal.finish(pending, checking: {
                    let current = try self.archive.read()
                    guard !current.isEmpty, current.revisionID == expected,
                          !current.document.goals.contains(where: { $0.id == pending.goalID }) else {
                        throw GoalArchivePolicy.stale
                    }
                })
                taskRecoveryNotice = "原目标已删除，已结束待补关联操作，保留已创建的计划任务。"
                return
            }
            if document.lastOperationID == pending.id || pending.rows.allSatisfy({ row in
                links.contains { link in
                    link.cycleID == pending.cycleID && link.goalID == pending.goalID &&
                    link.origin == row.origin && link.reviewIdentity == row.occurrence &&
                    link.isPrimaryGoal && link.isActive && (row.week == nil || link.candidateWeekIndex == row.week)
                }
            }) {
                let expected = generation
                try linkJournal.finish(pending, checking: {
                    guard try self.archive.read().revisionID == expected else { throw GoalArchivePolicy.stale }
                })
                return
            }
            let created = pending.rows.filter(\.isNew)
            if !created.isEmpty {
                let plan = try PlanStore.SearchSnapshot.read(home: home)
                let identities = Set(plan.items.map(\.id))
                if created.allSatisfy({ !identities.contains($0.taskID) }) {
                    // Only discard when a locked reread still proves no plan swap.
                    try linkJournal.finish(pending, checking: {
                        guard try PlanStore.SearchSnapshot.read(home: self.home).digest == plan.digest else {
                            throw PlanArchivePolicy.stale
                        }
                    })
                    return
                }
            }
            showPending(pending)
        } catch {
            taskRecoveryNotice = "待补关联记录尚未核实，已保留原记录。请刷新目标后再处理。"
            GoalArchivePolicy.log.error("Could not verify pending task associations")
        }
    }

    func pendingTaskReceipt(for goalID: UUID) -> GoalMultiStepReceipt? {
        pendingTaskGoalID == goalID ? pendingReceipt : nil
    }

    func discardPendingTaskLinks(for goalID: UUID) throws {
        guard let pending = try linkJournal.read(), pending.goalID == goalID,
              pending.id == pendingReceipt?.id else { throw GoalArchivePolicy.stale }
        try linkJournal.finish(pending)
        showPending(nil)
    }

    /// For a PlanEditor save whose separate goal write failed.
    func retainPendingTaskLink(_ item: PlanItem, toGoal goalID: UUID, in plans: PlanStore) throws {
        guard let goal = goals.first(where: { $0.id == goalID }), plans.reportHome == home,
              plans.items.contains(item) else { throw GoalArchivePolicy.stale }
        let pending = GoalPendingTaskLinks(
            id: UUID(), goalID: goalID, cycleID: goal.cycleID, isOutline: false,
            rows: [.init(item, week: nil, isNew: false)]
        )
        try linkJournal.reserve(pending)
        showPending(pending)
    }

    private static func applyBatch(
        _ pending: GoalPendingTaskLinks, tasks: [UUID: PlanItem], in doc: inout GoalArchiveDocument, at now: Date
    ) throws {
        guard doc.goals.contains(where: { $0.id == pending.goalID && $0.cycleID == pending.cycleID }) else {
            throw GoalArchivePolicy.stale
        }
        for row in pending.rows {
            guard let task = tasks[row.taskID], row.matches(task) else { throw PlanArchivePolicy.stale }
            try applyTaskLink(task, toGoal: pending.goalID, isPrimary: true,
                              candidateWeekIndex: row.week, sourceDocumentKey: row.source, sourceLine: row.line,
                              in: &doc, at: now)
        }
    }

    private func publishLinks(_ pending: GoalPendingTaskLinks, tasks: [UUID: PlanItem],
                              plans: PlanStore) throws -> GoalMultiStepReceipt {
        let checkPlan = plans.reviewRevisionCheck()
        let journal = linkJournal
        try mutate(operationID: pending.id, verifyBeforeCommit: {
            try checkPlan()
            try journal.check(pending)
        }) { doc, now in
            try Self.applyBatch(pending, tasks: tasks, in: &doc, at: now)
        }
        do {
            try journal.finish(pending)
        } catch {
            // The goal file was already committed. Never misreport this as a
            // failed association or encourage another task creation.
            taskRecoveryNotice = "任务关联已提交，恢复记录仍待核对。请刷新目标，不要重复创建。"
            GoalArchivePolicy.log.error("Could not retire committed goal task receipt")
        }
        showPending(nil)
        return pending.receipt()
    }

    private func commitTaskLinks(
        _ pending: GoalPendingTaskLinks, tasks: [UUID: PlanItem], additions: [PlanItem], plans: PlanStore
    ) throws -> GoalMultiStepReceipt {
        guard plans.reportHome == home, issue == nil else { throw GoalArchivePolicy.unavailable }
        try plans.checkRevision(plans.generation)
        try pending.validate()
        let previous = try archive.read()
        guard previous.revisionID == generation, previous.document.lastOperationID != pending.id else {
            throw GoalArchivePolicy.stale
        }
        var candidate = document
        try Self.applyBatch(pending, tasks: tasks, in: &candidate, at: clock())
        candidate.lastOperationID = pending.id
        try candidate.validate()
        guard try JSONEncoder().encode(candidate).count <= GoalArchivePolicy.maxBytes else {
            throw GoalArchivePolicy.unavailable
        }
        let journal = linkJournal
        if let prior = try journal.read(), document.lastOperationID == prior.id {
            try journal.finish(prior, checking: { try self.archive.check(previous) })
        }
        try journal.reserve(pending)
        do {
            func verify() throws {
                try archive.check(previous)
                try journal.check(pending)
            }
            if pending.isOutline {
                try plans.saveGoalOutline(additions, version: plans.generation, verify: verify)
            } else if let new = additions.first {
                try plans.save(new, replacing: nil, verifyBeforeCommit: verify)
            }
        } catch {
            do { try journal.finish(pending) }
            catch { GoalArchivePolicy.log.error("Could not retire aborted goal task receipt") }
            throw error
        }
        do {
            return try publishLinks(pending, tasks: tasks, plans: plans)
        } catch {
            showPending(pending)
            GoalArchivePolicy.log.notice("Goal association requires retry, op=\(pending.id.uuidString, privacy: .public)")
            return pending.receipt(message: GoalTaskLinkJournal.retry)
        }
    }

    @discardableResult
    func createLocalTaskAndLink(
        title: String, project: PlanFacet? = nil, estimatedMinutes: Int? = nil, planned: Date? = nil,
        parentID: UUID? = nil, sourceKey: EntryKey? = nil, libraryName: String? = nil, anchor: Clipping? = nil,
        toGoal goalID: UUID, candidateWeekIndex: Int? = nil, in planStore: PlanStore
    ) -> (task: PlanItem?, receipt: GoalMultiStepReceipt) {
        let id = UUID()
        do {
            guard let goal = goals.first(where: { $0.id == goalID }) else { throw GoalArchivePolicy.stale }
            let item = PlanItem(title: title, origin: .local, planned: planned, key: sourceKey,
                                libraryName: libraryName, project: project, anchor: anchor,
                                localParentID: parentID, estimatedMinutes: estimatedMinutes)
            let scope = try planStore.preferences.workScope.resolve(catalog: planStore.catalog)
            guard scope.includes(item) else { throw PlanWorkScope.outside }
            let pending = GoalPendingTaskLinks(
                id: id, goalID: goalID, cycleID: goal.cycleID, isOutline: false,
                rows: [.init(item, week: candidateWeekIndex, isNew: true)]
            )
            let receipt = try commitTaskLinks(pending, tasks: [item.id: item], additions: [item], plans: planStore)
            return (planStore.items.first { $0.id == item.id }, receipt)
        } catch {
            return (nil, GoalMultiStepReceipt(
                id: id, operationID: id, kind: .taskCreateAndLink, primaryArtifactStatus: .failedRetryable,
                linkArtifactStatus: .pending, createdTaskIDs: [], savedNoteKey: nil, savedNoteTitle: nil,
                weekPlanConfirmedAt: nil, goalCommitmentCount: .zero, errorMessage: error.localizedDescription
            ))
        }
    }

    @discardableResult
    func retryMissingTaskLinks(
        receipt: GoalMultiStepReceipt, toGoal goalID: UUID, candidateWeekIndex: Int? = nil,
        in planStore: PlanStore, visibleItems: [PlanItem]? = nil, mountedLibraryIDs: Set<UUID>? = nil
    ) throws -> GoalMultiStepReceipt {
        guard receipt.needsLinkRetry, planStore.reportHome == home,
              let pending = try linkJournal.read(), pending.goalID == goalID,
              pending.id == receipt.id, pending.id == receipt.operationID,
              pending.rows.map(\.taskID) == receipt.createdTaskIDs else {
            throw GoalCyclePolicy.ValidationError(field: "重试关联", message: "回执与原始目标或原任务不符，请重新核对。")
        }
        // candidateWeekIndex is retained for previous callers. Every row uses
        // its own saved week. A newly selected week never changes the intent.
        try planStore.checkRevision(planStore.generation)
        let allowed = try Self.linkableItems(in: planStore, visibleItems: visibleItems, mountedLibraryIDs: mountedLibraryIDs)
        for row in pending.rows {
            if let source = row.source, let mountedLibraryIDs, !mountedLibraryIDs.contains(source.library) {
                throw PlanWorkScope.outside
            }
        }
        return try publishLinks(pending, tasks: allowed, plans: planStore)
    }

    private static func linkableItems(in plans: PlanStore, visibleItems: [PlanItem]?,
                                      mountedLibraryIDs: Set<UUID>?) throws -> [UUID: PlanItem] {
        let scope = try plans.preferences.workScope.resolve(catalog: plans.catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let requested = visibleItems.map { Set($0.map(\.id)) }
        var records = [UUID: PlanItem]()
        for item in plans.items where !item.missing {
            guard requested?.contains(item.id) ?? (item.origin != .omniFocus),
                  GoalTaskAccess.allows(item, scope: scope, omniEnabled: visibleItems != nil,
                                        mountedLibraryIDs: mountedLibraryIDs) else { continue }
            guard records.updateValue(item, forKey: item.id) == nil else { throw PlanArchivePolicy.stale }
        }
        return records
    }

    @discardableResult
    func commitOutlinePreview(
        _ preview: GoalOutlinePreview, currentBody: String, currentModified: Date, libraryName: String?,
        planStore: PlanStore, workScopeSignature: String, visibleItems: [PlanItem]? = nil,
        mountedLibraryIDs: Set<UUID>? = nil, omniEnabled: Bool = false
    ) throws -> (createdTaskIDs: [UUID], linkedTaskIDs: [UUID], receipt: GoalMultiStepReceipt) {
        guard let goal = goals.first(where: { $0.id == preview.goalID }),
              let cycle = cycles.first(where: { $0.id == goal.cycleID }) else { throw GoalArchivePolicy.stale }
        if let mountedLibraryIDs, !mountedLibraryIDs.contains(preview.documentKey.library) {
            throw PlanWorkScope.outside
        }
        try GoalOutlineParser.validateBeforeCommit(
            preview: preview, currentBody: currentBody, currentModified: currentModified,
            currentGoalVersion: goal.version, currentWorkScopeSignature: workScopeSignature
        )
        // A bad edit belongs to its outline row, before any recovery journal is created.
        for row in preview.rows where row.selected {
            if let week = row.candidateWeekIndex,
               week < GoalCyclePolicy.executionWeeksRange.lowerBound || week > cycle.executionWeeks {
                throw GoalCyclePolicy.ValidationError(field: "第 \(row.lineNumber) 行", message: "候选周超出周期执行周范围。")
            }
        }
        let existing = try Self.linkableItems(in: planStore, visibleItems: visibleItems, mountedLibraryIDs: mountedLibraryIDs)
        let scope = try planStore.preferences.workScope.resolve(catalog: omniEnabled ? planStore.catalog : nil)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var projects = [String: PlanFacet]()
        for item in existing.values {
            if let project = item.project { projects[project.id] = project }
        }
        if omniEnabled, let catalog = planStore.catalog {
            for project in try catalog.projectFacets() where scope.allowsProject(project.id) {
                projects[project.id] = project
            }
        }
        var byRow = [UUID: PlanItem]()
        var tasks = [UUID: PlanItem]()
        var additions = [PlanItem]()
        var rows = [GoalPendingTaskLinks.Row]()
        let key = preview.documentKey.entryKey
        for row in preview.rows where row.selected {
            let task: PlanItem
            if let id = row.boundExistingTaskID {
                guard let item = existing[id], item.status.countsAsWork else { throw PlanArchivePolicy.stale }
                task = item
            } else {
                let parent = row.parentRowID.flatMap { byRow[$0] }
                let project = row.targetProjectID.flatMap { projects[$0] } ?? parent?.project
                guard row.targetProjectID == nil || project?.id == row.targetProjectID else {
                    throw GoalCyclePolicy.ValidationError(field: "第 \(row.lineNumber) 行", message: "目标项目不可用，请重新选择。")
                }
                task = PlanItem(title: row.title, origin: .local, key: key, libraryName: libraryName,
                                project: project, localParentID: parent?.id)
                guard scope.includes(task) else { throw PlanWorkScope.outside }
                additions.append(task)
            }
            byRow[row.id] = task
            tasks[task.id] = task
            rows.append(.init(task, week: row.candidateWeekIndex, source: key,
                              line: row.lineNumber, isNew: row.boundExistingTaskID == nil))
        }
        _ = try LocalTaskTree(planStore.items + additions)
        let pending = GoalPendingTaskLinks(id: preview.id, goalID: goal.id, cycleID: goal.cycleID,
                                           isOutline: true, rows: rows)
        let receipt = try commitTaskLinks(pending, tasks: tasks, additions: additions, plans: planStore)
        return (additions.map(\.id), receipt.linkArtifactStatus == .succeeded ? rows.map(\.taskID) : [], receipt)
    }

    func commitFolderRows(
        _ rows: [GoalFolderBreakdownRow], goalID: UUID, project: PlanFacet?,
        planStore: PlanStore, goalRevision: UUID, planRevision: UUID, omniEnabled: Bool
    ) throws -> GoalMultiStepReceipt {
        guard generation == goalRevision, planStore.generation == planRevision,
              let goal = goals.first(where: { $0.id == goalID }), goal.status == .active,
              let cycle = cycles.first(where: { $0.id == goal.cycleID }), cycle.status != .archived,
              pendingTaskReceipt(for: goal.id) == nil else { throw GoalArchivePolicy.stale }
        guard !rows.isEmpty, rows.count <= GoalCyclePolicy.maxOutlineItems else {
            throw GoalCyclePolicy.ValidationError(field: "任务列表", message: "任务数量需在 1 到 \(GoalCyclePolicy.maxOutlineItems) 项之间。")
        }
        let scope = try planStore.preferences.workScope.resolve(catalog: omniEnabled ? planStore.catalog : nil)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var seen = Set<String>(), tasks = [UUID: PlanItem](), additions = [PlanItem](), journalRows = [GoalPendingTaskLinks.Row]()
        for row in rows {
            guard row.selected else { throw GoalCyclePolicy.ValidationError(field: "任务列表", message: "仅可提交已选中的任务。") }
            guard row.week >= GoalCyclePolicy.executionWeeksRange.lowerBound, row.week <= cycle.executionWeeks else {
                throw GoalCyclePolicy.ValidationError(field: "候选周", message: "候选周超出周期执行周范围。")
            }
            let title = try GoalCyclePolicy.validateSingleLine(row.title, field: "任务标题", limit: GoalCyclePolicy.maxTitle)
            guard seen.insert(title).inserted else { throw GoalCyclePolicy.ValidationError(field: "任务标题", message: "任务标题存在重复。") }
            let task = PlanItem(title: title, origin: .local, project: project)
            guard scope.includes(task) else { throw PlanWorkScope.outside }
            tasks[task.id] = task; additions.append(task)
            journalRows.append(.init(task, week: row.week, isNew: true))
        }
        let pending = GoalPendingTaskLinks(id: UUID(), goalID: goal.id, cycleID: goal.cycleID,
                                           isOutline: true, rows: journalRows, isFolderBatch: true)
        return try commitTaskLinks(pending, tasks: tasks, additions: additions, plans: planStore)
    }
}
