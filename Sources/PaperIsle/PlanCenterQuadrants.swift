import SwiftUI
import IsleCore
import IslePlanning
import OSLog

enum PlanQuadrantUI {
    static func goalHelp(_ title: String) -> String { "所属周期目标：" + title }
    static let inheritanceHint = "这项任务随上级分级，没有可移除的自身标签。可直接选择其他象限。"
    static let followed = "已清除自身分级，随上级显示在 "
    static let onboarding = "通过标签区分轻重缓急。没有独立分级的子任务随上级显示，其他待办保留在「未分级」。"
    static let title = "四象限", icon = "square.grid.2x2"
    static let views = "四象限与甘特图", hint = "拖动或用任务菜单换标，计划日和截止日保持不变。"
    static let shortcut = "四象限 ⌥⌘4", key: KeyEquivalent = "4"
    static let settings = "配置四象限标签", unassigned = "未分级"
    static let newGroup = "在 OmniFocus 新建四象限标签组…"
    static let local = "创建本机四象限标签"
    static func splitCount(_ total: Int) -> String { "分段 × \(total)" }
    static let inherited = "随上级", subtask = "子任务"
    static let inheritedHint = "沿用上级任务分级", subtaskHint = "隶属上级任务的子任务"
    static let remove = "移出四象限", clearToParent = "清除自身分级，跟随上级"
    static let width: CGFloat = 720, height: CGFloat = 364, railWidth: CGFloat = 268
    static let sheet: CGFloat = 530, sheetHeight: CGFloat = 510, choiceWidth: CGFloat = 134
    static let settle = Duration.milliseconds(160)
    static let defaultHorizon = "默认日期范围"
    static let draftBorderOpacity = 0.35

    /// Existing reservations are useful context in every quadrant. The
    /// planning action remains limited to the second quadrant, where the
    /// long-term task workflow is exposed.
    static func showsNextStep(_ source: PlanQuadrant?, _ step: PlanNextStep) -> Bool {
        source == .q2 || step.nextStart != nil || step.active || step.needsScheduleReview
    }
}

@MainActor
struct PlanQuadrantRowActions {
    let item: PlanItem
    let row: PlanQuadrantProjection.Row
    let source: PlanQuadrant?
    let conflict: Bool
    let page: PlanQuadrantPage
    let unavailable: String?
    let move: (PlanQuadrant?) -> Void
    var continueTask: (() -> Void)? = nil
    var goalBadge: String? = nil
    var entering: Bool = false

    var details: some View {
        let tags = item.tags.filter { !page.config.managed.contains($0.id) }.map(\.name).joined(separator: "、")
        return HStack(spacing: MistLayout.gap) {
            if row.parentID != nil {
                let text = row.inherited ? PlanQuadrantUI.inherited : PlanQuadrantUI.subtask
                let note = row.inherited ? PlanQuadrantUI.inheritedHint : PlanQuadrantUI.subtaskHint
                Text(text).lineLimit(1).truncationMode(.tail).help(note).accessibilityLabel(note)
            }
            Text(item.origin.label).lineLimit(1).help(item.origin.label)
            if page.config.groupMode != .project || item.status == .done || row.parentOnly {
                ProjectHeadingCaption(item: item)
            }
            if let due = row.effectiveDue {
                Text(due.formatted(Desktop.dateFormat) + " 截止")
                    .foregroundStyle(due < page.input.request.today && item.status != .done ? Color.red : Ink.secondary)
                    .fixedSize()
            }
            if let parts = item.scheduleParts, let first = parts.first {
                Text(first.uses(PlanPolicy.calendar.timeZone) ? PlanQuadrantUI.splitCount(parts.count) :
                    PlannerCardUI.checkZone).lineLimit(TaskBoardUI.single)
            } else if let day = item.planned {
                Text(day.formatted(Desktop.dateFormat) + " 计划").lineLimit(1)
            }
            if !tags.isEmpty { Text(verbatim: tags).lineLimit(1).help(tags) }
            if let goalBadge {
                Label(goalBadge, systemImage: GoalsUI.icon)
                    .lineLimit(TaskBoardUI.single).foregroundStyle(Ink.accent).help(PlanQuadrantUI.goalHelp(goalBadge))
            }
            if page.focus.contains(item.id) { Image(systemName: "star.fill").accessibilityLabel("本周重点") }
        }.foregroundStyle(Ink.secondary).font(.caption)
    }

    @ViewBuilder var choices: some View {
        if let unavailable { Text(unavailable) }
        else {
            if conflict, let source {
                Button("清理冲突，保留" + source.numeral) {
                    guard !entering else { return }
                    move(source)
                }
                .disabled(entering || page.directory.issue(page.config.tagIDs[source]) != nil)
                Divider()
            }
            ForEach(PlanQuadrant.allCases) { q in
                let id = page.config.tagIDs[q]
                let invalid = page.directory.issue(id) != nil
                let localOnly = item.origin == .omniFocus && !(id.map(page.directory.remote.contains) ?? false)
                Button(q.numeral + "  " + q.title + (localOnly && !invalid ? "（仅本机）" : "")) {
                    guard !entering else { return }
                    move(q)
                }
                .disabled(entering || invalid || localOnly)
            }
            Button(row.fallback != nil ? PlanQuadrantUI.clearToParent : PlanQuadrantUI.remove) {
                guard !entering else { return }
                move(nil)
            }
            .disabled(entering || !item.tags.contains { page.config.managed.contains($0.id) })
        }
    }
    @ViewBuilder private var progress: some View {
        if let continueTask, item.isUnfinished {
            Button(ProgressEntryUI.label(item)) {
                guard !entering else { return }
                continueTask()
            }
            .disabled(entering)
            Divider()
        }
    }
    @ViewBuilder var context: some View {
        progress
        Menu("移至象限") { choices }.disabled(entering)
    }
    var menu: some View {
        Menu {
            progress
            choices
            Divider()
            ProjectHeadingMenu(item: item)
            PlanInsertionButtons(item: item).disabled(entering)
        } label: {
            Image(systemName: conflict ? "exclamationmark.triangle.fill" : "ellipsis.circle")
                .foregroundStyle(conflict ? Color.orange : Ink.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(entering)
        .accessibilityLabel(conflict ? "含多优先级标签，移至象限" : "移至象限")
        .help(unavailable ?? (conflict ? "含多优先级标签，点击清理" : "移至象限"))
    }
}

extension PlanCenter {
    func openQuadrants() {
        guard !entering, !importing, !writes.busy, store.issue == nil, dialog == nil else { return }
        clearFeedback()
        section = .quadrants
    }

    var canBuildGroup: Bool {
        model.omniEnabled && store.catalog?.supportsWriting == true && store.catalog?.droppedTagIDs != nil
            && store.catalog?.mutuallyExclusiveTagIDs != nil && !sync.requiresRefresh && !writes.busy && !importing
    }

    /// Resolve once per board render. A recurring task keeps its ID but its
    /// next execution cannot inherit an old execution's primary goal.
    private var quadrantGoalBadges: [UUID: String] {
        let goals = model.goals
        guard goals.issue == nil, goals.hasPersistedArchive, let cycle = goals.activeCycle else { return [:] }
        let active = goals.links(for: cycle.id).filter(\.isPrimaryGoal)
        guard !active.isEmpty else { return [:] }
        let titles = Dictionary(goals.goals(in: cycle.id).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let libraries = Set(model.shelves.map(\.id))
        var origins = [UUID: GoalSourceOrigin]()
        for item in GoalTaskAccess.visibleItems(model: model, store: store) {
            origins[item.reviewIdentity] = GoalStore.sourceOrigin(for: item.origin)
        }
        var badges = [UUID: String]()
        for link in active where origins[link.reviewIdentity] == link.origin {
            if let document = link.sourceDocumentKey, !libraries.contains(document.library) { continue }
            badges[link.reviewIdentity] = titles[link.goalID]
        }
        return badges
    }

    var quadrantBoard: some View {
        let badges = quadrantGoalBadges
        return PlanQuadrantView(store: store, request: request, requiresRefresh: sync.requiresRefresh,
            canBuildGroup: canBuildGroup, insertion: quadrantInsertion, entering: entering,
            preparing: inlinePreparation != nil,
            settingsRevision: quadrantSettingsRevision,
            clearSelection: { filter.selected.removeAll() },
            settings: { page, create in
                guard !entering, request == page.input.request else {
                    if entering { PlanWorkflow.log.debug("Blocked quadrant settings during inline draft") }
                    return
                }
                dialog = .quadrantSettings(page, createGroup: create)
            },
            save: { page, config in
                perform {
                    guard !entering, request == page.input.request else { throw PlanArchivePolicy.stale }
                    try store.updateQuadrantConfig(config, directory: page.directory, version: request.version)
                }
            },
            create: { page, q, day in
                guard request == page.input.request, inlineDraftContext.permits(.create) else {
                    if entering { PlanWorkflow.log.debug("Blocked quadrant create during inline draft") }
                    return
                }
                quadrantInsertion = q
                beginInlineCreation(.init(version: store.generation, day: day, filter: filter, quadrant: q))
            }, row: { page, row, source, index in
                AnyView(quadrantRow(page, row: row, source: source, index: index,
                                    goalBadge: badges[row.item.reviewIdentity]))
            }, move: moveQuadrant, createdID: createdID, checkCreated: creationVisibility,
            session: boardSession, rules: model.planner.actions.values.rules, dateChanged: refreshBoardDates)
    }

    @ViewBuilder private func quadrantRow(_ page: PlanQuadrantPage, row: PlanQuadrantProjection.Row,
                                          source: PlanQuadrant?, index: PlannerLaneIndex?, goalBadge: String?) -> some View {
        let item = row.item
        let payload = PlanDragPayload(sessionID: dragSession, storeGeneration: page.input.request.version,
                                      taskID: item.id, fromBacklog: source == nil)
        let reason = quadrantRestriction(item, page)
        let options = PlanQuadrantRowActions(item: item, row: row, source: source, conflict: row.conflict, page: page,
            unavailable: reason, move: { _ = moveQuadrant(page, payload, $0) },
            continueTask: item.origin == .omniFocus && sync.requiresRefresh ? nil : {
                guard !entering else {
                    PlanWorkflow.log.debug("Blocked quadrant continueTask during inline draft")
                    return
                }
                guard viewingQuadrants, request == page.input.request, page.rows[item.id] == item else {
                    problem = PlanArchivePolicy.stale.message
                    return
                }
                openTaskProgress(item)
            },
            goalBadge: goalBadge,
            entering: entering)
        let boardCard = index?.card(for: item)
        let task = PlanCalendarTaskRow(item: item, today: page.input.request.today, group: .tag, compact: true,
            review: false, running: boardCard?.execution == .doing, phase: boardCard?.phase,
            edit: {
                guard viewingQuadrants, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked quadrant edit during inline draft") }
                    return
                }
                edit(item)
            },
            toggle: {
                guard viewingQuadrants, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked quadrant toggle during inline draft") }
                    return
                }
                toggle(item)
            },
            reveal: { reveal(item) },
            omniEnabled: model.omniEnabled, completion: page.completion, justCreated: item.id == createdID,
            availability: row.availability, isWeeklyFocus: page.focus.contains(item.id),
            toggleWeeklyFocus: {
                guard !entering else {
                    PlanWorkflow.log.debug("Blocked quadrant weekly focus toggle during inline draft")
                    return
                }
                guard viewingQuadrants, request == page.input.request, !importing,
                      dialog == nil, store.items.contains(item) else { problem = PlanArchivePolicy.stale.message; return }
                toggleWeeklyFocus(item, weekStart: page.week)
            },
            quickReschedule: { day, reason in
                guard viewingQuadrants, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked quadrant quickReschedule during inline draft") }
                    return
                }
                handleQuickReschedule(item, to: day, reason: reason)
            }, quadrant: options)
            .padding(.vertical, MistLayout.buttonInset)
            .environment(\.planInsertion, PlanInsertionAction(external: insertionAction.external) { anchor, kind in
                guard !entering else {
                    PlanWorkflow.log.debug("Blocked quadrant insertion during inline draft")
                    return
                }
                guard request == page.input.request, page.rows[anchor.id] == anchor else {
                    problem = PlanArchivePolicy.stale.message
                    return
                }
                insert(anchor, kind: kind, quadrant: source)
            })
        let content = VStack(alignment: .leading, spacing: MistLayout.compact) {
            task
            if let index, let card = boardCard, let title = index.title(for: card) {
                HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                    Button { locateBoard(page, card: card, index: index) } label: {
                        Label(title, systemImage: TaskBoardUI.icon).lineLimit(TaskBoardUI.single)
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Ink.accent)
                    .help(PlannerCardUI.locateBoard).disabled(entering)
                    if title != card.phase.label, card.phase.hasReservationLabel || card.phase == .doing {
                        Text(card.phase.label).font(.caption).foregroundStyle(card.phase.color)
                    }
                    if let step = card.nextStep(now: index.scope.now,
                        catalog: model.omniEnabled ? store.catalog : nil, settings: store.preferences.effectiveCapacity),
                       PlanQuadrantUI.showsNextStep(source, step) {
                        let allowed = source == .q2 && card.allowsNextStep && index.access.canSchedule(item) &&
                            row.availability.isAvailable && !entering && (item.origin != .omniFocus || !sync.requiresRefresh)
                        PlanNextStepView(step: step, showProgress: false, showReminder: true,
                            perform: allowed ? { advance(card, $0, index.scope.version) } : nil)
                    }
                }
                .padding(.leading, PlanCalendarLayout.statusSize + PlanCalendarLayout.taskGap)
                .padding(.bottom, MistLayout.gap)
            }
        }
        .background(boardSession.quadrants.target?.matches(item) == true ? Ink.chrome : Color.clear)
        VStack(alignment: .leading, spacing: .zero) {
            if let title = page.parentCaption(for: row, source: source) { PlannerParentCaption(title: title) }
            if reason == nil && !entering {
                content.draggable(PlanQuadrantTransfer(quadrantTask: payload)) {
                    Text(verbatim: item.title).lineLimit(1).padding(MistLayout.gap)
                }
            } else { content }
        }
    }

    func quadrantRestriction(_ item: PlanItem, _ page: PlanQuadrantPage) -> String? {
        if item.origin == .omniFocus {
            guard let id = item.remoteID, model.omniEnabled else { return OmniWritePolicy.unavailable.message }
            if page.protected.contains(id) { return OmniWritePolicy.protectedTitle.message }
            if sync.requiresRefresh { return OmniWritePolicy.pending.message }
            if store.catalog?.supportsWriting != true { return OmniWritePolicy.refresh.message }
        }
        return nil
    }

    func moveQuadrant(_ page: PlanQuadrantPage, _ payload: PlanDragPayload, _ target: PlanQuadrant?) -> Bool {
        changePriority(page, payload, target, from: .quadrants)
    }

    func changePriority(_ page: PlanQuadrantPage, _ payload: PlanDragPayload, _ target: PlanQuadrant?,
                        from origin: Section) -> Bool {
        guard section == origin, viewingQuadrants || viewingTaskBoard, !inspector.protectsInput,
              !entering, !importing, !writes.busy, dialog == nil, !model.inProgress else {
            if entering {
                let originName = origin == .taskBoard ? "board" : (origin == .quadrants ? "quadrants" : "other")
                PlanWorkflow.log.debug("Blocked priority move during inline draft, origin=\(originName, privacy: .public)")
            }
            return false
        }
        do {
            guard request == page.input.request, page.input.pending == sync.requiresRefresh else {
                throw PlanArchivePolicy.stale
            }
            let item = try page.resolve(payload, session: dragSession, version: store.generation)
            if let reason = quadrantRestriction(item, page) { throw Problem(reason) }
            let fallback = target == nil ? page.fallbacks[item.id] : nil
            if fallback != nil && !item.tags.contains(where: { page.config.managed.contains($0.id) }) {
                throw Problem(PlanQuadrantUI.inheritanceHint)
            }
            let move = try PlanQuadrantMove(item: item, version: store.generation, config: page.config,
                directory: page.directory, target: target, milestone: store.preferences.effectiveCapacity.milestoneTagID)
            clearFeedback()
            if item.origin == .omniFocus {
                let draft = try move.remoteDraft(in: store, enabled: model.omniEnabled)
                dialog = .quadrantMove(move, draft)
            } else {
                quadrantUndo = try move.applyLocal(in: store, enabled: model.omniEnabled)
                if let fallback { feedback = PlanQuadrantUI.followed + fallback.numeral + " " + fallback.title }
                else { feedback = "已移至" + (target.map { $0.numeral + " " + $0.title } ?? PlanQuadrantUI.unassigned) }
            }
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}
