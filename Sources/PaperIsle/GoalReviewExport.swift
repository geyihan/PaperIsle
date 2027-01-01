import Foundation
import IsleCore
import IslePlanning
import IsleStorage
import OSLog

// MARK: - Scope-Verified Cycle Review Preview & Export (Section 12 & 14 / C09 / D05 / D08)

enum GoalReviewExportError: LocalizedError, Equatable, Sendable {
    case scopeChanged
    case libraryUnavailable
    case restrictedExportBlocked
    case pendingDelivery
    case alreadyDelivered
    case emptyContent
    case noteLinkRetryRequired

    var errorDescription: String? {
        switch self {
        case .scopeChanged:
            "工作范围、挂载资料库、扩展状态或归档版本已变化，旧复盘预览已失效，请重新核对。"
        case .libraryUnavailable:
            "目标知识库不可用或为只读，无法保存复盘笔记。"
        case .restrictedExportBlocked:
            "当前工作范围包含受限记录，无法完整核对；已隐藏受限明细与可倒推汇总，停止复制或导出。"
        case .pendingDelivery:
            "此周期有未核对的笔记写入。请先核对原笔记，再补全关联。"
        case .alreadyDelivered:
            "此周期已有复盘笔记，可直接打开原笔记编辑。"
        case .emptyContent:
            "至少选择一个导出章节。"
        case .noteLinkRetryRequired:
            "没有待重试的笔记关联记录。"
        }
    }
}

/// Captures the exact authorization & data state when a cycle review preview was generated.
/// Re-validated right before copy or Markdown export (Section 14 / D05).
struct GoalReviewScopeStamp: Equatable, Sendable {
    let workScope: PlanWorkScope
    let omniEnabled: Bool
    let mountedLibraryIDs: Set<UUID>
    let planGeneration: UUID
    let goalGeneration: UUID
    let timeZoneID: String
    let targetLibraryID: UUID?
    let targetLibraryRevision: UUID?
    let targetLibraryMode: AccessMode?
    let targetLibraryName: String?
}

struct GoalReviewPreviewOptions: Codable, Equatable, Sendable {
    var sections: [GoalReviewExportSection]
    var includeTaskTitles: Bool
    var includeMaterialReferences: Bool
    var includePrivateMotivation: Bool
    var summaryText: String
    var lessonsText: String
    var nextFocusText: String

    func apply(to record: inout GoalCycleReviewRecord) {
        record.summaryText = summaryText
        record.lessonsText = lessonsText
        record.nextFocusText = nextFocusText
        record.selectedSections = sections
        record.includeTaskTitles = includeTaskTitles
        record.includeMaterialReferences = includeMaterialReferences
        record.includePrivateMotivation = includePrivateMotivation
    }

    func validate() throws {
        guard !sections.isEmpty, Set(sections).count == sections.count else {
            throw GoalReviewExportError.emptyContent
        }
        for value in [summaryText, lessonsText, nextFocusText] {
            _ = try GoalCyclePolicy.validateMultiLine(value, field: "复盘文字", limit: GoalCyclePolicy.maxNote, allowEmpty: true)
        }
    }

    init(from record: GoalCycleReviewRecord?) {
        self.sections = record?.selectedSections ?? GoalReviewExportSection.defaultSelected
        self.includeTaskTitles = record?.includeTaskTitles ?? false
        self.includeMaterialReferences = record?.includeMaterialReferences ?? false
        self.includePrivateMotivation = record?.includePrivateMotivation ?? false
        self.summaryText = record?.summaryText ?? ""
        self.lessonsText = record?.lessonsText ?? ""
        self.nextFocusText = record?.nextFocusText ?? ""
    }
}

struct GoalReviewPreview: Equatable, Sendable {
    let id: UUID
    let cycleID: UUID
    let title: String
    let markdown: String
    let stamp: GoalReviewScopeStamp
    let options: GoalReviewPreviewOptions
    let hasRestrictedContent: Bool
    let aggregate: GoalCycleExecutionAggregate
    let totalGoalAttributedMinutes: Int
    let totalActualMinutes: Int
    let targetLibraryNotice: String
}

/// Resolve by the occurrence retained by the link. A later occurrence may reuse the source row's id.
struct GoalReviewAccess: Sendable {
    private struct Occurrence: Hashable {
        let origin: GoalSourceOrigin
        let id: UUID
    }

    let restricted: Bool
    let visibleLinkedIDs: Set<UUID>

    init(cycle: GoalCycle, goals: [GoalItem], observations: [GoalObservation],
         links: [GoalTaskLink], commitments: [GoalWeekCommitment], tasks: [GoalTaskSnapshot],
         mounted: Set<UUID>, omniEnabled: Bool, includeTaskData: Bool, effortWindow: Range<Date>?, now: Date) {
        func inaccessible(_ ref: GoalDocumentRef?) -> Bool {
            ref.map { !mounted.contains($0.library) } ?? false
        }
        func visible(_ task: GoalTaskSnapshot) -> Bool {
            task.isVisibleInCurrentScope && !task.isRestrictedByScope && !task.isMissing &&
            (task.origin != .omniFocus || omniEnabled)
        }

        let byOccurrence = Dictionary(grouping: tasks) { Occurrence(origin: $0.origin, id: $0.reviewIdentity) }
        let evidence = GoalEvidenceAccess(tasks: tasks, mounted: mounted, omniEnabled: omniEnabled,
                                          goals: goals, observations: observations,
                                          commitments: commitments.filter { $0.cycleID == cycle.id },
                                          links: links.filter { $0.cycleID == cycle.id })
        var blocked = inaccessible(cycle.visionNoteKey)
        var resolved = Set<UUID>()
        for goal in goals where goal.cycleID == cycle.id {
            if goal.materialKeys.contains(where: { inaccessible($0) }) ||
                goal.milestones.contains(where: { !evidence.allows($0) }) {
                blocked = true
            }
        }
        for observation in observations where observation.cycleID == cycle.id {
            if !evidence.allows(observation) { blocked = true }
        }
        for commitment in commitments where commitment.cycleID == cycle.id {
            if commitment.stageDeliveries.contains(where: {
                inaccessible($0.documentKey) || ($0.sourceOrigin == .omniFocus && !omniEnabled)
            }) { blocked = true }
        }
        // A summary without linked tasks or time data need not disclose unrelated missing instances.
        if includeTaskData {
            for link in links where link.cycleID == cycle.id {
                if let end = link.unlinkedAt {
                    // Closed ownership intervals still contribute time but never task titles.
                    guard link.isPrimaryGoal, let effortWindow, link.linkedAt < effortWindow.upperBound,
                          end > effortWindow.lowerBound, !evidence.isRemovedLocalHistory(link, now: now) else { continue }
                }
                let matches = byOccurrence[Occurrence(origin: link.origin, id: link.reviewIdentity)] ?? []
                guard matches.count == 1, let task = matches.first, visible(task),
                      !inaccessible(link.sourceDocumentKey) else {
                    blocked = true
                    continue
                }
                if link.isActive { resolved.insert(task.id) }
            }
        }
        restricted = blocked
        visibleLinkedIDs = resolved
    }
}

enum GoalReviewMarkdownBuilder {

    /// Builds an immutable, scope-checked Markdown review preview.
    /// - Default options export summary-only content and exclude private motivation/tradeoffs,
    ///   customer labels, and external OmniFocus IDs (Section 12 & 14 / D08).
    /// - When any week or material is restricted by current `workScope` / `omniEnabled` /
    ///   unmounted library, restricted details and inferable totals are hidden (D05).
    static func buildPreview(
        cycle: GoalCycle,
        goals: [GoalItem],
        observations: [GoalObservation],
        links: [GoalTaskLink],
        commitments: [GoalWeekCommitment],
        settlements: [GoalWeekSettlement],
        items: [PlanItem],
        preferences: PlanPreferences,
        catalog: OmniCatalog?,
        omniEnabled: Bool,
        mountedLibraryIDs: Set<UUID>,
        planGeneration: UUID,
        goalGeneration: UUID,
        options: GoalReviewPreviewOptions,
        targetLibraryID: UUID?,
        targetLibraryName: String?,
        targetLibraryIsSharedOrEditable: Bool,
        now: Date,
        targetLibraryRevision: UUID? = nil,
        targetLibraryMode: AccessMode? = nil
    ) throws -> GoalReviewPreview {
        try options.validate()
        let goals = goals.filter { $0.cycleID == cycle.id }
        let observations = observations.filter { $0.cycleID == cycle.id }
        let windows = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }
        var weeklyTasksByIndex = [Int: [GoalTaskSnapshot]]()
        let selected = Set(options.sections)

        for win in windows {
            try Task.checkCancellation()
            let snaps = try GoalStore.taskSnapshots(
                from: items,
                preferences: preferences,
                catalog: catalog,
                omniEnabled: omniEnabled,
                mountedLibraryIDs: mountedLibraryIDs,
                weekWindow: win,
                now: now
            )
            weeklyTasksByIndex[win.index] = snaps
        }

        var effortWindow: Range<Date>?
        if selected.contains(.timeGaps), let first = windows.first, let last = windows.last {
            let start = max(first.start, cycle.activatedAt ?? first.start)
            let end = min(now, last.endExclusive, cycle.endedEarlyAt ?? last.endExclusive)
            if start < end { effortWindow = start..<end }
        }
        let access = GoalReviewAccess(
            cycle: cycle, goals: goals, observations: observations, links: links, commitments: commitments,
            tasks: windows.first.flatMap { weeklyTasksByIndex[$0.index] } ?? [],
            mounted: mountedLibraryIDs, omniEnabled: omniEnabled,
            includeTaskData: selected.contains(.projectsAndMaterials) || selected.contains(.timeGaps),
            effortWindow: effortWindow, now: now
        )
        let summary = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle, commitments: commitments, settlements: settlements,
            links: links, weeklyTasksByIndex: weeklyTasksByIndex, now: now
        )
        let restricted = summary.hasRestrictedSuppression || access.restricted
        let aggregate = restricted ? GoalSettlementEngine.restrictedAggregate(for: cycle) : summary
        let totalMinutes = aggregate.points.reduce(0) { $0 + $1.totalActualMinutes }
        let goalMinutes = aggregate.points.reduce(0) { sum, pt in
            sum + pt.goalActualMinutesByGoalID.values.reduce(0, +)
        }

        var lines = [String]()
        let noteTitle = "\(cycle.title) · 周期复盘"
        lines.append("# \(noteTitle)")
        lines.append("")
        lines.append("- 周期：\(cycle.startWeekKey) 起 · \(cycle.executionWeeks) 个执行周（复盘周不计入执行分母）")
        lines.append("- 状态：\(cycle.effectiveStatus(at: now).label)")

        if restricted {
            lines.append("- 范围提示：\(GoalCyclePolicy.restrictedSummaryNotice)")
        } else {
            lines.append("- 覆盖范围：已结算 \(aggregate.settledWeekCount) 周，未确认 \(aggregate.unconfirmedWeekCount) 周，待核对 \(aggregate.pendingVerificationWeekCount) 周")
        }
        lines.append("")

        if selected.contains(.originalAndChanges), !restricted {
            lines.append("## 原始目标与变更")
            for goal in goals {
                lines.append("- **\(goal.title)**（状态：\(goal.status.label)，截止第 \(goal.targetWeek) 周）")
                lines.append("  - 原始指标：\(goal.originalPrimaryMetric.name)（\(goal.originalPrimaryMetric.kind.label)）")
                if goal.version > 1, !goal.revisions.isEmpty {
                    for rev in goal.revisions {
                        lines.append("  - v\(rev.version) 调整：\(rev.reason)（变更时进度 \(rev.observedSummaryAtChange)）")
                    }
                }
                if options.includePrivateMotivation {
                    if !goal.motivation.isEmpty { lines.append("  - 动机：\(goal.motivation)") }
                    if !goal.tradeoffs.isEmpty { lines.append("  - 取舍：\(goal.tradeoffs)") }
                }
            }
            lines.append("")
        }

        if selected.contains(.finalOutcomes) {
            lines.append("## 最终成果")
            if restricted {
                lines.append("当前工作范围受限，已隐藏可能反推受限记录的明细与汇总。")
            } else {
                for goal in goals {
                    let eval = try GoalMetricEngine.evaluate(
                        goal: goal, observations: observations, cycle: cycle,
                        currentWeekIndex: cycle.executionWeeks, now: now
                    )
                    var row = "- **\(goal.title)**：\(eval.primary.primaryDisplay)（\(eval.primary.detailDisplay)）"
                    if let orig = eval.originalPrimary {
                        row += "；原口径对照：\(orig.primaryDisplay)"
                    }
                    lines.append(row)
                }
            }
            lines.append("")
        }

        if selected.contains(.executionSummary) {
            lines.append("## 执行记录")
            if restricted {
                lines.append(GoalCyclePolicy.restrictedSummaryNotice)
            } else {
                lines.append("- 累计承诺兑现：\(aggregate.totalFulfilled)/\(aggregate.totalCommitted)（\(aggregate.aggregateRateText)）")
                for pt in aggregate.points {
                    switch pt.coverage {
                    case .settled:
                        lines.append("- 第 \(pt.weekIndex) 周（\(pt.weekKey)）：\(pt.fulfilled ?? 0)/\(pt.total ?? 0)")
                    case .provisional:
                        lines.append("- 第 \(pt.weekIndex) 周（\(pt.weekKey)）：暂计 \(pt.fulfilled ?? 0)/\(pt.total ?? 0)")
                    case .unconfirmed:
                        lines.append("- 第 \(pt.weekIndex) 周（\(pt.weekKey)）：未确认（—）")
                    case .pendingVerification:
                        lines.append("- 第 \(pt.weekIndex) 周（\(pt.weekKey)）：待核对")
                    case .restricted:
                        lines.append("- 第 \(pt.weekIndex) 周（\(pt.weekKey)）：受限")
                    }
                }
            }
            lines.append("")
        }

        if selected.contains(.timeGaps) {
            lines.append("## 时间差距")
            if restricted {
                lines.append("当前工作范围受限，时间汇总暂不输出。")
            } else {
                lines.append("- 周期可核验总投入：\(formatHours(totalMinutes))")
                lines.append("- 明确关联目标投入（按主归属去重）：\(formatHours(goalMinutes))")
                lines.append("- 说明：临时工作与目标相关允许交叉，两者不重复相加。")
            }
            lines.append("")
        }

        if selected.contains(.projectsAndMaterials) {
            lines.append("## 项目与资料")
            if restricted {
                lines.append("部分关联资料或任务不在当前挂载/授权范围内，已略去受限引用。")
            } else {
                if options.includeTaskTitles {
                    let linkedIDs = access.visibleLinkedIDs
                    let visibleTitles = items.filter { linkedIDs.contains($0.id) && !$0.missing }.map(\.title)
                    if visibleTitles.isEmpty {
                        lines.append("- 暂无可见关联任务")
                    } else {
                        for title in visibleTitles {
                            lines.append("- 任务：\(title)")
                        }
                    }
                } else {
                    lines.append("- 关联任务：\(access.visibleLinkedIDs.count) 项（默认仅汇总计数，不输出任务标题与外部标识）")
                }
                if options.includeMaterialReferences {
                    let refs = goals.flatMap(\.materialKeys).filter { mountedLibraryIDs.contains($0.library) }
                    lines.append("- 关联本机资料引用：\(refs.count) 份")
                }
            }
            lines.append("")
        }

        if selected.contains(.lessons) {
            lines.append("## 经验总结")
            let text = options.lessonsText.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(text.isEmpty ? "（未填写）" : text)
            lines.append("")
        }

        if selected.contains(.carryoverDecisions) {
            lines.append("## 遗留决定")
            let summary = options.summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(summary.isEmpty ? "遗留未完成任务保留原项目与原标识，可在归档后择项继承至下一周期草稿。" : summary)
            lines.append("")
        }

        if selected.contains(.nextFocus) {
            lines.append("## 下一轮重点")
            let next = options.nextFocusText.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(next.isEmpty ? "（未填写）" : next)
            lines.append("")
        }

        let targetNotice: String
        if let name = targetLibraryName {
            if targetLibraryIsSharedOrEditable {
                targetNotice = "将保存为普通 Markdown 笔记到「\(name)」。该笔记保留编辑权且不会随后台目标变更自动改写；请注意：保存后的普通笔记将受目标知识库既有共享设置与 MCP 授权范围影响。"
            } else {
                targetNotice = "将保存为本机普通 Markdown 笔记到「\(name)」。保存后保留独立编辑权，不受后台目标数据变更改写；若该库开启了共享或 MCP，将遵循该库现有范围。"
            }
        } else {
            targetNotice = "请选择一个可写的本机知识库作为保存目标。"
        }

        let stamp = GoalReviewScopeStamp(
            workScope: preferences.workScope,
            omniEnabled: omniEnabled,
            mountedLibraryIDs: mountedLibraryIDs,
            planGeneration: planGeneration,
            goalGeneration: goalGeneration,
            timeZoneID: TimeZone.current.identifier,
            targetLibraryID: targetLibraryID,
            targetLibraryRevision: targetLibraryRevision,
            targetLibraryMode: targetLibraryMode,
            targetLibraryName: targetLibraryName
        )

        return GoalReviewPreview(
            id: UUID(),
            cycleID: cycle.id,
            title: noteTitle,
            markdown: restricted ? GoalCyclePolicy.restrictedSummaryNotice : lines.joined(separator: "\n"),
            stamp: stamp,
            options: options,
            hasRestrictedContent: restricted,
            aggregate: aggregate,
            totalGoalAttributedMinutes: goalMinutes,
            totalActualMinutes: totalMinutes,
            targetLibraryNotice: targetNotice
        )
    }

    /// Re-verifies authorization scope, mounted libraries, time zone, and revisions
    /// right before clipboard copy or Markdown note save (D05).
    static func validateBeforeOutput(
        preview: GoalReviewPreview,
        currentWorkScope: PlanWorkScope,
        currentOmniEnabled: Bool,
        currentMountedLibraryIDs: Set<UUID>,
        currentPlanGeneration: UUID,
        currentGoalGeneration: UUID,
        currentTimeZoneID: String = TimeZone.current.identifier,
        requireTargetLibraryWritable: Bool = false,
        writableLibraryIDs: Set<UUID>? = nil
    ) throws {
        guard preview.stamp.workScope == currentWorkScope,
              preview.stamp.omniEnabled == currentOmniEnabled,
              preview.stamp.mountedLibraryIDs == currentMountedLibraryIDs,
              preview.stamp.planGeneration == currentPlanGeneration,
              preview.stamp.goalGeneration == currentGoalGeneration,
              preview.stamp.timeZoneID == currentTimeZoneID else {
            throw GoalReviewExportError.scopeChanged
        }
        guard !preview.hasRestrictedContent else {
            throw GoalReviewExportError.restrictedExportBlocked
        }
        if requireTargetLibraryWritable {
            guard let targetID = preview.stamp.targetLibraryID,
                  writableLibraryIDs?.contains(targetID) == true else {
                throw GoalReviewExportError.libraryUnavailable
            }
        }
    }

    private static func formatHours(_ minutes: Int) -> String {
        let hours = Double(minutes) / 60.0
        if minutes % 60 == 0 { return "\(minutes / 60) 小时" }
        return "\(GoalMetricFormat.number(hours)) 小时（\(minutes) 分钟）"
    }
}

// MARK: - Two-Step Review Note Save & Retryable Link (Section 12 & 14 / C09)

@MainActor
enum GoalReviewNoteExporter {
    private static func reserve(
        preview: GoalReviewPreview, libraryID: UUID, store: GoalStore, checking verify: () throws -> Void
    ) throws -> GoalReviewDelivery {
        guard preview.stamp.targetLibraryID == libraryID, store.issue == nil,
              store.cycles.contains(where: { $0.id == preview.cycleID }) else {
            throw GoalReviewExportError.scopeChanged
        }
        _ = try GoalCyclePolicy.validateSingleLine(preview.title, field: "复盘笔记标题", limit: GoalCyclePolicy.maxTitle)
        let current = store.reviewRecord(for: preview.cycleID)
        guard current?.exportedNoteKey == nil else { throw GoalReviewExportError.alreadyDelivered }
        let pending = GoalReviewDelivery(
            cycleID: preview.cycleID, operationID: preview.id,
            key: EntryKey(library: libraryID, document: UUID()),
            reviewVersion: current?.version, options: preview.options
        )
        try pending.reserve(home: store.home, checking: verify)
        return pending
    }

    private static func finish(_ pending: GoalReviewDelivery, title: String, store: GoalStore) -> GoalMultiStepReceipt {
        do { return try pending.attach(to: store, title: title) }
        catch {
            GoalArchivePolicy.log.error("Review note saved, link pending, op=\(pending.operationID.uuidString, privacy: .public)")
            return pending.receipt(title: title, linked: false)
        }
    }

    static func exportToLibrary(
        preview: GoalReviewPreview,
        library: Library,
        goalStore: GoalStore,
        currentWorkScope: PlanWorkScope,
        currentOmniEnabled: Bool,
        currentMountedLibraryIDs: Set<UUID>,
        currentPlanGeneration: UUID
    ) throws -> (updatedLibrary: Library, receipt: GoalMultiStepReceipt) {
        try GoalReviewMarkdownBuilder.validateBeforeOutput(
            preview: preview, currentWorkScope: currentWorkScope, currentOmniEnabled: currentOmniEnabled,
            currentMountedLibraryIDs: currentMountedLibraryIDs, currentPlanGeneration: currentPlanGeneration,
            currentGoalGeneration: goalStore.generation, requireTargetLibraryWritable: true,
            writableLibraryIDs: [library.id]
        )
        let snapshot = try goalStore.archive.read()
        guard snapshot.revisionID == preview.stamp.goalGeneration,
              preview.stamp.targetLibraryRevision.map({ $0 == library.revision }) ?? true else {
            throw GoalReviewExportError.scopeChanged
        }
        let pending = try reserve(preview: preview, libraryID: library.id, store: goalStore) {
            try goalStore.archive.check(snapshot)
        }
        let doc = Document(id: pending.key.document, title: preview.title, body: preview.markdown)
        let updated = try LibraryStore.save(doc, in: library)
        return (updated, finish(pending, title: doc.title, store: goalStore))
    }

    static func exportViaWorkspace(
        preview: GoalReviewPreview,
        targetLibraryID: UUID,
        workspace: Workspace,
        goalStore: GoalStore,
        planStore: PlanStore
    ) async throws -> GoalMultiStepReceipt {
        try GoalReviewMarkdownBuilder.validateBeforeOutput(
            preview: preview, currentWorkScope: planStore.preferences.workScope,
            currentOmniEnabled: workspace.omniEnabled, currentMountedLibraryIDs: Set(workspace.shelves.map(\.id)),
            currentPlanGeneration: planStore.generation, currentGoalGeneration: goalStore.generation,
            requireTargetLibraryWritable: true, writableLibraryIDs: Set(workspace.writable.map(\.id))
        )
        guard let target = workspace.writable.first(where: { $0.id == targetLibraryID }),
              target.library.revision == preview.stamp.targetLibraryRevision,
              target.mode == preview.stamp.targetLibraryMode,
              target.displayName == preview.stamp.targetLibraryName else { throw GoalReviewExportError.scopeChanged }
        try planStore.checkRevision(preview.stamp.planGeneration)
        let archive = goalStore.archive
        let snapshot = try archive.read()
        guard snapshot.revisionID == preview.stamp.goalGeneration else { throw GoalReviewExportError.scopeChanged }
        let planCheck = planStore.reviewRevisionCheck()
        let permissions = MaterialReviewStamp(workspace, customer: nil)
        let files = workspace.files
        let check: @Sendable () throws -> Void = {
            try permissions.checkAccess(files)
            try planCheck()
            try archive.check(snapshot)
            guard TimeZone.current.identifier == preview.stamp.timeZoneID else { throw GoalReviewExportError.scopeChanged }
        }
        let pending = try reserve(preview: preview, libraryID: targetLibraryID, store: goalStore, checking: check)
        let doc = Document(id: pending.key.document, title: preview.title, body: preview.markdown)
        let key = try await workspace.saveGoalReviewNote(doc, in: targetLibraryID) {
            try check()
            guard try GoalReviewDelivery.read(cycleID: pending.cycleID, home: archive.home) == pending else {
                throw GoalReviewExportError.scopeChanged
            }
        }
        guard key == pending.key else { throw GoalReviewExportError.scopeChanged }
        return finish(pending, title: doc.title, store: goalStore)
    }

    static func retryAttachNote(
        receipt: GoalMultiStepReceipt,
        cycleID: UUID,
        goalStore: GoalStore
    ) throws -> GoalMultiStepReceipt {
        guard receipt.kind == .reviewNoteExportAndLink, receipt.needsLinkRetry,
              let pending = try GoalReviewDelivery.read(cycleID: cycleID, home: goalStore.home),
              pending.operationID == receipt.operationID, pending.key == receipt.savedNoteKey,
              let title = receipt.savedNoteTitle else { throw GoalReviewExportError.noteLinkRetryRequired }
        return try pending.attach(to: goalStore, title: title)
    }
}

/// Capture a small equatable identity separately so updates never compare entire task lists.
struct GoalReviewRequest: Equatable, Sendable {
    let cycleID: UUID
    let stamp: GoalReviewScopeStamp

    @MainActor
    init(cycleID: UUID, model: Workspace, plans: PlanStore, store: GoalStore, target: Shelf? = nil) {
        self.cycleID = cycleID
        stamp = GoalReviewScopeStamp(
            workScope: plans.preferences.workScope, omniEnabled: model.omniEnabled,
            mountedLibraryIDs: Set(model.shelves.map(\.id)), planGeneration: plans.generation,
            goalGeneration: store.generation, timeZoneID: TimeZone.current.identifier,
            targetLibraryID: target?.id, targetLibraryRevision: target?.library.revision,
            targetLibraryMode: target?.mode, targetLibraryName: target?.displayName
        )
    }

    @MainActor
    func makePreview(store: GoalStore, plans: PlanStore, options: GoalReviewPreviewOptions) async throws -> GoalReviewPreview {
        guard let cycle = store.cycles.first(where: { $0.id == cycleID }),
              store.generation == stamp.goalGeneration, plans.generation == stamp.planGeneration,
              store.issue == nil, plans.issue == nil else { throw GoalReviewExportError.scopeChanged }
        let input = store.document
        let items = plans.items
        let catalog = plans.catalog
        let preferences = plans.preferences
        let now = store.clock()
        let checkPlan = plans.reviewRevisionCheck()
        let archive = store.archive
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try checkPlan()
            let snapshot = try archive.read()
            guard snapshot.revisionID == stamp.goalGeneration else { throw GoalReviewExportError.scopeChanged }
            let result = try GoalReviewMarkdownBuilder.buildPreview(
                cycle: cycle, goals: input.goals, observations: input.observations,
                links: input.links, commitments: input.commitments, settlements: input.settlements,
                items: items, preferences: preferences, catalog: catalog,
                omniEnabled: stamp.omniEnabled, mountedLibraryIDs: stamp.mountedLibraryIDs,
                planGeneration: stamp.planGeneration, goalGeneration: stamp.goalGeneration, options: options,
                targetLibraryID: stamp.targetLibraryID, targetLibraryName: stamp.targetLibraryName,
                targetLibraryIsSharedOrEditable: stamp.targetLibraryMode == .editor,
                now: now, targetLibraryRevision: stamp.targetLibraryRevision, targetLibraryMode: stamp.targetLibraryMode
            )
            try Task.checkCancellation()
            try checkPlan()
            try archive.check(snapshot)
            guard result.stamp == stamp else { throw GoalReviewExportError.scopeChanged }
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
}
