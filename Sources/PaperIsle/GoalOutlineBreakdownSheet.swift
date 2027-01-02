import SwiftUI
import IsleCore
import IslePlanning

internal enum GoalOutlineWeekDistribution {
    static let buttonTitle = "均分到剩余周"

    static func distribute(
        _ rows: [GoalOutlinePreviewRow],
        currentWeekIndex: Int,
        executionWeeks: Int
    ) -> [GoalOutlinePreviewRow] {
        guard GoalCyclePolicy.executionWeeksRange.contains(executionWeeks),
              currentWeekIndex >= 1,
              currentWeekIndex <= executionWeeks,
              rows.count <= GoalCyclePolicy.maxOutlineItems else {
            return rows
        }

        let eligibleIndices = rows.indices.filter { rows[$0].selected && !rows[$0].hasBlockingIssue }
        guard !eligibleIndices.isEmpty else { return rows }

        let weekCount = executionWeeks - currentWeekIndex + 1
        let (baseCount, remainder) = eligibleIndices.count.quotientAndRemainder(dividingBy: weekCount)

        var updated = rows
        var cursor = 0
        for weekOffset in 0..<weekCount {
            let quota = baseCount + (weekOffset < remainder ? 1 : 0)
            let week = currentWeekIndex + weekOffset
            for _ in 0..<quota {
                updated[eligibleIndices[cursor]].candidateWeekIndex = week
                cursor += 1
            }
        }
        return updated
    }
}

/// Local Markdown outline batch breakdown preview sheet (Section 06 / A09).
/// Never modifies the source Markdown document or its checkboxes.
struct GoalOutlineBreakdownSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let goal: GoalItem
    let currentWeekIndex: Int
    let onFinished: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var selectedDocKey: EntryKey?
    @UIState private var preview: GoalOutlinePreview?
    @UIState private var errorMessage: String?
    private enum FolderCopy {
        static let buttonTitle = "从文件夹…"
        static let unavailable = "目标、工作范围已变化或存在待处理回执，请刷新后再操作。"
        static func created(_ count: Int) -> String { "已从文件夹创建并关联 \(count) 项任务。" }
    }

    private struct FolderSnapshot: Identifiable {
        let id = UUID()
        let signature: String
        let planRevision: UUID
        let goalRevision: UUID
        let excludedTitles: Set<String>
        let projects: [PlanFacet]
    }

    @UIState private var parsing: Task<Void, Never>?
    @UIState private var projects: [PlanFacet] = []
    @UIState private var folderSnapshot: FolderSnapshot?
    @UIState private var folderReceiptMessage: String?

    private var availableEntries: [Entry] {
        model.shelves.flatMap { shelf in
            shelf.library.documents.map { Entry(library: shelf.library, mode: shelf.mode, doc: $0) }
        }
    }

    private var workScopeSignature: String {
        let mounted = model.shelves.map { $0.id.uuidString }.sorted().joined(separator: ",")
        return "\(planStore.generation)-\(goalStore.generation)-\(model.omniEnabled)-\(mounted)"
    }

    private var currentPreview: GoalOutlinePreview? {
        guard let preview, preview.workScopeSignature == workScopeSignature,
              let key = selectedDocKey, key == preview.documentKey.entryKey,
              let entry = model.materialEntry(key), entry.doc.modified == preview.documentModified else {
            return nil
        }
        return preview
    }

    private func invalidatePreview() {
        parsing?.cancel()
        parsing = nil
        preview = nil
        projects = []
    }

    private func distributeSelectedWeeks() {
        guard var latestPreview = currentPreview else { return }
        let updatedRows = GoalOutlineWeekDistribution.distribute(
            latestPreview.rows,
            currentWeekIndex: currentWeekIndex,
            executionWeeks: cycle.executionWeeks
        )
        guard updatedRows != latestPreview.rows else { return }
        latestPreview.rows = updatedRows
        self.preview = latestPreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label("从笔记大纲批量拆解本地行动", systemImage: "list.bullet.indent")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("只读解析，不写回正文复选框").font(.caption).foregroundStyle(Ink.secondary)
                Button(FolderCopy.buttonTitle) { openFolderPicker() }
                    .controlSize(.small)
                    .disabled(goalStore.pendingReceipt != nil)
            }
            .padding(PlannerLayout.margin)
            Divider()

            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Text("来源笔记").font(.callout.weight(.medium))
                    Picker("来源笔记", selection: $selectedDocKey) {
                        Text("请选择知识库笔记…").tag(Optional<EntryKey>.none)
                        ForEach(availableEntries, id: \.id) { entry in
                            Text("\(entry.libraryName) › \(entry.doc.title)").tag(Optional(entry.id))
                        }
                    }
                    .labelsHidden()
                    Button("生成预览") { generatePreview() }
                        .disabled(selectedDocKey == nil || parsing != nil)
                    if parsing != nil { ProgressView().controlSize(.small) }
                }

                if let preview = currentPreview {
                    if preview.exceededLimit {
                        Text("大纲超过单次上限，只展示前 \(GoalCyclePolicy.maxOutlineItems) 项和首条超限行，请分批处理。")
                            .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                    }
                    HStack {
                        Text("共识别 \(preview.rows.count) 条大纲项，已跳过 \(preview.skippedNonActionLineCount) 行代码/引文/空行。")
                            .font(.caption).foregroundStyle(Ink.secondary)
                        Spacer()
                        Text("已勾选 \(preview.rows.filter(\.selected).count) 项")
                            .font(.caption.weight(.medium)).foregroundStyle(Ink.accent)
                        Button(GoalOutlineWeekDistribution.buttonTitle) {
                            distributeSelectedWeeks()
                        }
                        .controlSize(.small)
                        .disabled(!preview.rows.contains { $0.selected && !$0.hasBlockingIssue })
                    }
                }
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                if let binding = previewBinding {
                    LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                        ForEach(binding.rows) { $row in
                            outlineRowView(row: $row)
                        }
                    }
                    .padding(PlannerLayout.margin)
                } else {
                    BlankState(
                        symbol: "doc.text.magnifyingglass",
                        title: "选择一篇知识库笔记预览大纲",
                        detail: "系统自动跳过代码块、引文与空行，已完成条目默认不选，支持手动绑定已有任务。"
                    )
                    .frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .background(Ink.paper)

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
                    .padding(.horizontal, PlannerLayout.margin).padding(.top, 6)
            }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认拆解并关联到目标") { commit() }
                    .mistPrimaryAction()
                    .disabled(currentPreview?.rows.contains(where: \.selected) != true ||
                              goalStore.pendingReceipt != nil)
            }
            .padding(PlannerLayout.margin)
        }
        .frame(width: 680, height: 540)
        .mistSheet().foregroundStyle(Ink.primary)
        .onDisappear { invalidatePreview() }
        .onChange(of: selectedDocKey) { _, _ in
            invalidatePreview()
            errorMessage = nil
        }
        .onChange(of: workScopeSignature) { _, _ in
            if parsing != nil || preview != nil {
                invalidatePreview()
                errorMessage = "目标、计划或可见范围已变化，请重新生成预览。"
            }
        }
        .sheet(item: $folderSnapshot, onDismiss: handleFolderSheetDismiss) { snapshot in
            GoalFolderBreakdownPicker(
                excluded: snapshot.excludedTitles,
                startWeek: currentWeekIndex,
                lastWeek: cycle.executionWeeks,
                projects: snapshot.projects,
                onAccept: { rows, projectID in
                    try commitFolder(rows, projectID: projectID, snapshot: snapshot)
                }
            )
        }
    }

    private var previewBinding: Binding<GoalOutlinePreview>? {
        guard let snapshot = currentPreview else { return nil }
        return Binding(
            get: { currentPreview ?? snapshot },
            set: { updated in
                guard currentPreview?.id == updated.id else { return }
                preview = updated
            }
        )
    }

    private func outlineRowView(row: Binding<GoalOutlinePreviewRow>) -> some View {
        let item = row.wrappedValue
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: MistLayout.gap) {
                Toggle("", isOn: row.selected)
                    .labelsHidden()
                    .disabled(item.hasBlockingIssue)
                Text("L\(item.lineNumber)").font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                    .frame(width: 34, alignment: .leading)
                Text(verbatim: item.title)
                    .font(item.isHeading ? .callout.weight(.semibold) : .callout)
                    .strikethrough(item.isCompletedInSource)
                    .padding(.leading, CGFloat(item.indentLevel) * 14)
                Spacer()
                if !projects.isEmpty && item.boundExistingTaskID == nil {
                    Picker("目标项目", selection: row.targetProjectID) {
                        Text("未指定项目").tag(Optional<String>.none)
                        ForEach(projects) { project in
                            Text(verbatim: project.fullName).tag(Optional(project.id))
                        }
                    }
                    .labelsHidden().frame(maxWidth: 128)
                }
                Picker("候选周", selection: row.candidateWeekIndex) {
                    Text("未定周").tag(Optional<Int>.none)
                    ForEach(1...cycle.executionWeeks, id: \.self) { wk in
                        Text("第 \(wk) 周").tag(Optional(wk))
                    }
                }
                .labelsHidden().frame(width: 84)
            }
            if !item.similarCandidates.isEmpty {
                HStack(spacing: 6) {
                    Text("相似已有任务（手动绑定，不自动合并）：").font(.caption2).foregroundStyle(Ink.secondary)
                    Picker("绑定", selection: row.boundExistingTaskID) {
                        Text("新建本机任务").tag(Optional<UUID>.none)
                        ForEach(item.similarCandidates) { cand in
                            Text("绑定：\(cand.title)").tag(Optional(cand.id))
                        }
                    }
                    .labelsHidden().frame(maxWidth: 240)
                }
                .padding(.leading, 42)
            }
            if !item.issues.isEmpty {
                Text(item.issues.map(\.label).joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(item.hasBlockingIssue ? .red : PlanCalendarLayout.amber)
                    .padding(.leading, 42)
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func openFolderPicker() {
        guard folderReceiptMessage == nil, goalStore.pendingReceipt == nil,
              goalStore.goals.contains(where: { $0.id == goal.id && $0.status == .active }),
              let scope = try? planStore.preferences.workScope.resolve(catalog: model.omniEnabled ? planStore.catalog : nil),
              !scope.unavailable else {
            errorMessage = FolderCopy.unavailable
            return
        }
        errorMessage = nil
        let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
        var byID = [String: PlanFacet]()
        for task in visible {
            if let project = task.project, scope.allowsProject(project.id) { byID[project.id] = project }
        }
        if model.omniEnabled, let facets = try? planStore.catalog?.projectFacets() {
            for facet in facets where scope.allowsProject(facet.id) { byID[facet.id] = facet }
        }
        folderSnapshot = FolderSnapshot(
            signature: workScopeSignature, planRevision: planStore.generation, goalRevision: goalStore.generation,
            excludedTitles: Set(visible.map(\.title)),
            projects: byID.values.sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
        )
    }

    private func commitFolder(_ rows: [GoalFolderBreakdownRow], projectID: String?, snapshot: FolderSnapshot) throws {
        guard folderReceiptMessage == nil, goalStore.pendingReceipt == nil,
              workScopeSignature == snapshot.signature,
              goalStore.goals.contains(where: { $0.id == goal.id && $0.status == .active }) else {
            throw GoalArchivePolicy.stale
        }
        let scope = try planStore.preferences.workScope.resolve(catalog: model.omniEnabled ? planStore.catalog : nil)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let project = try projectID.map { id -> PlanFacet in
            guard let matched = snapshot.projects.first(where: { $0.id == id }),
                  scope.allowsProject(matched.id) else { throw PlanWorkScope.outside }
            return matched
        }
        let receipt = try goalStore.commitFolderRows(
            rows, goalID: goal.id, project: project, planStore: planStore,
            goalRevision: snapshot.goalRevision, planRevision: snapshot.planRevision, omniEnabled: model.omniEnabled
        )
        folderReceiptMessage = receipt.errorMessage ?? FolderCopy.created(rows.count)
    }

    private func handleFolderSheetDismiss() {
        guard let message = folderReceiptMessage else { return }
        folderReceiptMessage = nil
        onFinished(message)
        dismiss()
    }

    private func generatePreview() {
        invalidatePreview()
        errorMessage = nil
        guard let key = selectedDocKey, let entry = model.materialEntry(key) else {
            errorMessage = "找不到所选笔记或资料库已卸载。"
            return
        }
        guard let currentGoal = goalStore.goals.first(where: { $0.id == goal.id && $0.status == .active }),
              let scope = try? planStore.preferences.workScope.resolve(catalog: model.omniEnabled ? planStore.catalog : nil),
              !scope.unavailable else {
            errorMessage = "目标或工作范围已变化，请刷新后再操作。"
            return
        }
        let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
        var byID = [String: PlanFacet]()
        for task in visible {
            if let project = task.project { byID[project.id] = project }
        }
        if model.omniEnabled, let facets = try? planStore.catalog?.projectFacets() {
            for facet in facets where scope.allowsProject(facet.id) { byID[facet.id] = facet }
        }
        projects = byID.values.sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
        let projectID = currentGoal.linkedProjectIDs.first { byID[$0] != nil }
        let week = currentWeekIndex
        let signature = workScopeSignature
        let source = entry.doc
        parsing = Task { @MainActor in
            defer { if !Task.isCancelled { parsing = nil } }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    let existing = visible.filter { $0.status.countsAsWork }.map {
                        GoalExistingTaskCandidate(id: $0.id, title: $0.title, projectName: $0.project?.fullName,
                                                  origin: GoalStore.sourceOrigin(for: $0.origin))
                    }
                    return try GoalOutlineParser.parse(
                        text: source.body, documentKey: GoalDocumentRef(key), documentModified: source.modified,
                        goalID: currentGoal.id, goalVersion: currentGoal.version, workScopeSignature: signature,
                        existingTasks: existing, defaultProjectID: projectID, defaultWeekIndex: week
                    )
                }
                let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                  onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard selectedDocKey == key, signature == workScopeSignature,
                      let live = model.materialEntry(key),
                      value.matchesSource(body: live.doc.body, modified: live.doc.modified) else {
                    errorMessage = "来源笔记或工作范围已变化，请重新生成预览。"
                    return
                }
                preview = value
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func commit() {
        errorMessage = nil
        guard let current = currentPreview, let key = selectedDocKey, let entry = model.materialEntry(key) else {
            invalidatePreview()
            errorMessage = "来源笔记或可见范围已变化，请重新生成预览。"
            return
        }
        do {
            let outcome = try goalStore.commitOutlinePreview(
                current, currentBody: entry.doc.body, currentModified: entry.doc.modified,
                libraryName: entry.libraryName, planStore: planStore, workScopeSignature: workScopeSignature,
                visibleItems: GoalTaskAccess.visibleItems(model: model, store: planStore),
                mountedLibraryIDs: Set(model.shelves.map(\.id)), omniEnabled: model.omniEnabled
            )
            invalidatePreview()
            if let problem = outcome.receipt.errorMessage {
                onFinished(problem)
            } else {
                onFinished("已拆解并关联 \(outcome.linkedTaskIDs.count) 项行动（新建 \(outcome.createdTaskIDs.count) 项），原文保持不变。")
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
