import SwiftUI
import IsleCore
import OSLog

struct DayEveningSheet: View {
    private enum Layout {
        static let size = CGSize(width: 716, height: 496)
        static let footer: CGFloat = 54, itemGap: CGFloat = 2, statGap: CGFloat = 4
        static let title = "当日收尾", icon = "moon.stars"
        static let unavailable = "无法核对所选范围", warning = "exclamationmark.triangle"
        static let remaining = "当日未完成任务", complete = "当前范围没有待收尾的任务"
        static let doneIcon = "checkmark.circle", empty = "所选日期和范围内没有排期、完成或用时记录。"
        static let review = "可在个人日报中核对当日投入和完成记录。"
        static let close = "关闭", work = "工作日报…"
        static let workHelp = "打开 OmniFocus 工作日报，默认使用今天和当前客户范围。"
        static let confirm = "确认顺延", cancel = "取消顺延", preview = "仅本机批量顺延"
        static let conflicts = "剩余任务均有时间冲突，请核对开始时刻、截止时间和上级任务限制。"
        static let batch = "仅本机批量调整", next = "移至次日…", monday = "移至下周一…", remove = "移回未排期"
        static let movableOnly = "批量调整保留已分段和已固定的排期。"
        static let smart = "智能顺延…"
        static let reviewed = "已保存核对。补排另行确认，其他时段保留。"
        static let savedPrefix = "已保存核对。"
        static let restrict = "上级或受限任务，请在详情核对"
        static let changed = Problem("日期、来源或计划已变，请重新打开收尾。")
        static let scope = "按工作范围收尾，包含全部已启用来源和项目，不受清单筛选影响。"
        static let write = "写回 OmniFocus…", remoteNext = "移至次日…", remoteMonday = "移至下周一…"
        static let localNext = "本机移至次日…", localRemove = "本机未排期", single = "仅本机顺延"
        static let deadline = "次日原时刻不可用，请核对截止时间和上级任务限制"
        static let nextReason = "当日收尾顺延至次日", mondayReason = "当日收尾顺延至下周一"
        static let removeReason = "当日收尾移回未排期"
        static let removed = "已移回未排期。"
        static func retained(_ count: Int) -> String { "保留了 \(count) 项重复任务的排期。" }
        static let check = "标为已完成", checkIcon = "circle", external = "外部完成…"
        static let confirmExternal = "在 OmniFocus 中标记完成？", cancelExternal = "取消", done = "确认完成"
        static let externalNote = "\n只提交此项的完成状态。OmniFocus 可能联动完成上级任务。"
        static let verified = "OmniFocus 已核实完成。"
        static func completed(_ item: PlanItem) -> String { "已完成「\(item.title)」。" }
        static func moved(_ date: Date) -> String { "已移至 \(date.formatted(Desktop.dateFormat))。" }
        static func committed(_ count: Int, skipped: Int) -> String {
            let suffix = skipped > .zero ? "（跳过 \(skipped) 项时间冲突）" : ""
            return "已移动 \(count) 项任务\(suffix)。"
        }
        static func externalMoves(_ count: Int) -> String { "已核实 \(count) 项外部改期。" }
        static func target(_ day: Date, count: Int) -> String {
            "将 \(count) 项任务移至 \(day.formatted(Desktop.dateFormat))"
        }
    }

    private struct MoveDraft: Identifiable {
        typealias Update = (before: PlanItem, after: PlanItem, reason: String)
        let id = UUID()
        let zone = TimeZone.current
        let version: UUID
        let filter: PlanFilter
        let target: Date?
        let changes: [UUID: Date]
        let updates: [Update]
        let hierarchy: PlannerListHierarchy
        let skipped: Int
        var single = false
        var retained = Int.zero
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let today: Date
    let filter: PlanFilter
    var personal = false
    private var catalog: OmniCatalog? { model.omniEnabled ? store.catalog : nil }
    @UIState private var batch: OmniBatch?
    let canOpenWorkDay: Bool
    let openWorkDayReport: () -> Void
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var error: String?
    @UIState private var message: String?
    @UIState private var completion: OmniEveningCompletion?
    @UIState private var saving = false

    @UIState private var report: DayPersonalReportPreview.Input?
    @UIState private var pending: MoveDraft?
    @UIState private var smartBatch: SmartBatchInput?
    @UIState private var missed: MissedPartReview?

    // Do not authorize a stored OmniFocus copy simply because a local task is
    // visible. The personal report and every closing action use the same input.
    static func personalItems(_ items: [PlanItem], catalog: OmniCatalog?) throws -> [PlanItem] {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard let catalog else { return items.filter { $0.origin != .omniFocus } }
        try catalog.validate(items: items)
        let groups = WeekBaseline.Groups(items: items, catalog: catalog)
        return items.filter(groups.includes)
    }

    private func validateDay() throws {
        if personal && !PlanPolicy.calendar.isDateInToday(today) { throw Layout.changed }
    }

    private func closingList(includeHierarchy: Bool) throws -> DayRoutineModel.EveningList {
        if let issue = store.issue { throw Problem(issue) }
        try validateDay()
        let items = personal ? try Self.personalItems(store.items, catalog: catalog) : store.items
        return try DayRoutineModel.eveningList(
            in: items, today: today, catalog: catalog,
            preferences: store.preferences, filter: filter, dependencies: store.dependencies,
            includeHierarchy: includeHierarchy
        )
    }

    private var tomorrow: Date {
        PlanPolicy.calendar.dateInterval(of: .day, for: today)?.end ?? today
    }

    private var nextMonday: Date {
        DayRoutineModel.nextMonday(after: today)
    }

    var body: some View {
        Group {
            if let missed {
                MissedPartPanel(request: missed, current: missed.version == store.generation,
                                submit: { try resolve(missed, choice: $0) }, cancel: { self.missed = nil })
                    .id(missed.id)
            } else if let smartBatch {
                SmartBatchPanel(model: model, store: store, input: smartBatch,
                                validateSource: validateDay,
                                cancel: { self.smartBatch = nil }, finish: finish)
                    .id(smartBatch.id)
            } else if let report {
                DayPersonalReportPreview(model: model, store: store, sync: model.omniRefresh,
                                         input: report, filter: filter, back: { self.report = nil })
                    .id(report.id)
            } else if let pending, let target = pending.target {
                movePreview(pending, to: target)
            } else {
                switch Result(catching: { try closingList(includeHierarchy: true) }) {
                case .success(let data):
                    wrapUp(data.summary, hierarchy: data.hierarchy)
                case .failure(let failure):
                    VStack {
                        BlankState(symbol: Layout.warning, title: Layout.unavailable, detail: failure.localizedDescription)
                        Button(Layout.close) { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .frame(width: Layout.size.width, height: Layout.size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onChange(of: model.omniEnabled) { _, _ in
            missed = nil
            if pending != nil {
                pending = nil
                error = Layout.changed.message
            }
            guard personal else { return }
            smartBatch = nil
            report = nil
            batch = nil
            completion = nil
            message = nil
            error = Layout.changed.message
        }
        .sheet(item: $batch) { draft in
            let hierarchy = (try? closingList(includeHierarchy: true).hierarchy) ?? .empty
            OmniBatchPreview(model: model, batch: draft, hierarchy: hierarchy) { result in
                message = Layout.externalMoves(result.verified)
                error = result.complete ? nil : OmniBatch.Policy.unknown
            }
        }
        .alert(Layout.confirmExternal, isPresented: Binding(get: { completion != nil },
            set: { if !$0 { completion = nil } }), presenting: completion) { request in
                Button(Layout.cancelExternal, role: .cancel) {}
                Button(Layout.done) { complete(request) }
        } message: { request in
            Text(verbatim: request.item.title + Layout.externalNote)
        }
    }

    private func wrapUp(_ data: DayRoutineModel.EveningSnapshot, hierarchy: PlannerListHierarchy) -> some View {
        let version = store.generation
        let movable = data.movable
        let limits = try? GanttDateBounds.Index(timeBlocks: store.items, catalog: store.catalog)
        let needsCatalog = store.preferences.workScope.requiresCatalog || filter.customer != nil ||
            (personal && catalog != nil)
        let access = GanttMove.Access(catalog: catalog, items: store.items)
        let candidates = data.remainingToday.filter(access.canSchedule)
        return VStack(spacing: .zero) {
            HStack {
                Label(Layout.title, systemImage: Layout.icon).font(.title3.weight(.semibold))
                Spacer()
                Text(data.scopeText).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                Text(today.formatted(Desktop.dateFormat)).foregroundStyle(Ink.secondary)
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    if personal {
                        Text(Layout.scope).font(.caption).foregroundStyle(Ink.secondary)
                    }
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        HStack(spacing: PlannerLayout.gap) {
                            statBlock(DayReportText.planned, DayReportText.ratio(data.plan.finished, data.plan.total),
                                      tone: Ink.primary)
                            statBlock(DayReportText.completed, DayReportText.count(data.completedToday.count),
                                      tone: Ink.completion)
                            statBlock(DayReportText.unfinished, DayReportText.count(data.remainingToday.count),
                                      tone: data.remainingToday.isEmpty ? Ink.secondary : PlanCalendarLayout.amber)
                        }
                        Text(DayReportText.completions(data))
                        Text(DayReportText.progress(data))
                        Divider()
                        Text(DayReportText.times(data)).monospacedDigit()
                        Text(DayReportText.timingNote(data)).font(.caption).foregroundStyle(Ink.secondary)
                    }
                    .font(.callout)
                    .padding(MistLayout.interval)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))

                    GoalEveningRiskSection(model: model, store: store, goals: model.goals, today: today)

                    if !data.remainingToday.isEmpty {
                        HStack {
                            Text(Layout.remaining).font(.headline)
                            Spacer()
                            Button(Layout.smart) {
                                openClosing(candidates, version: version, hierarchy: hierarchy)
                            }.disabled(candidates.isEmpty)
                            Menu(Layout.batch) {
                                Button(Layout.next) { moveAllRemaining(to: tomorrow, reason: Layout.nextReason) }
                                Button(Layout.monday) { moveAllRemaining(to: nextMonday, reason: Layout.mondayReason) }
                                Button(Layout.remove) { moveAllRemaining(to: nil, reason: Layout.removeReason) }
                                    .disabled(!movable.contains { $0.localRepeat == nil })
                            }.fixedSize().disabled(movable.isEmpty)
                            if model.omniEnabled, movable.contains(where: { $0.origin == .omniFocus }) {
                                Menu(Layout.write) {
                                    Button(Layout.remoteNext) { preview(movable, to: tomorrow) }
                                    Button(Layout.remoteMonday) { preview(movable, to: nextMonday) }
                                }.fixedSize().disabled(model.omniRefresh.requiresRefresh)
                            }
                        }

                        if movable.count < data.remainingToday.count {
                            Text(Layout.movableOnly).font(.caption).foregroundStyle(Ink.secondary)
                        }
                        // A local batch immediately applies to every movable
                        // task. Keep those targets in view until the batch ends.
                        PlannerTaskRows(data.remainingToday, hierarchy: hierarchy, item: \.self,
                                        locked: !movable.isEmpty) { item in
                            let tomorrowConflict = item.scheduleParts == nil && (limits?.conflicts(item, on: tomorrow) ?? true)
                            HStack(spacing: MistLayout.gap) {
                                if item.origin != .omniFocus {
                                    Button { markDone(item) } label: {
                                        Image(systemName: Layout.checkIcon).foregroundStyle(Ink.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help(Layout.check)
                                } else if model.omniEnabled {
                                    Button(Layout.external) {
                                        completion = OmniEveningCompletion(item: item, version: version,
                                                                            day: today, filter: filter)
                                    }.disabled(model.omniRefresh.requiresRefresh)
                                }
                                VStack(alignment: .leading, spacing: Layout.itemGap) {
                                    Text(verbatim: item.title).font(.callout.weight(.medium))
                                    if access.canSchedule(item) {
                                        TimelineView(.everyMinute) { _ in
                                            let decision = DayClosingDecision(item: item, now: .now,
                                                settings: store.preferences.effectiveCapacity, catalog: catalog)
                                            Text(decision.label).font(.caption2)
                                                .foregroundStyle(decision.selected ? Ink.accent : Ink.secondary)
                                        }
                                    } else {
                                        Text(Layout.restrict).font(.caption2).foregroundStyle(Ink.secondary)
                                    }
                                    if tomorrowConflict && SmartBatchInput.movable(item) {
                                        Text(Layout.deadline)
                                            .font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                                    }
                                }
                                Spacer()
                                if item.scheduleParts != nil, access.canSchedule(item) {
                                    MissedPartButton(item: item, day: today) { part in
                                        openReview(item, part: part, version: version)
                                    }
                                } else if SmartBatchInput.movable(item) {
                                    Button(Layout.localNext) { moveSingle(item, to: tomorrow, reason: Layout.nextReason) }
                                        .disabled(tomorrowConflict)
                                    Button(Layout.localRemove) { moveSingle(item, to: nil, reason: Layout.removeReason) }
                                        .disabled(item.localRepeat != nil)
                                        .help(item.localRepeat == nil ? Layout.remove : LocalRepeatPolicy.needsDate)
                                }
                            }
                            .padding(MistLayout.gap)
                            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                        }
                    } else {
                        BlankState(symbol: Layout.doneIcon, title: Layout.complete,
                                   detail: data.hasTasks ? Layout.review : Layout.empty)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(PlannerLayout.margin)
            }
            .background(Ink.paper)

            Divider()
            HStack(spacing: MistLayout.interval) {
                if saving { ProgressView().controlSize(.small) }
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(2)
                } else if let message {
                    Text(message).font(.callout).foregroundStyle(Ink.accent).lineLimit(2)
                }
                Spacer()
                Button(Layout.close) { dismiss() }.keyboardShortcut(.cancelAction)
                if model.omniEnabled && !personal {
                    Button(Layout.work) {
                        dismiss()
                        openWorkDayReport()
                    }
                    .disabled(!canOpenWorkDay)
                    .help(canOpenWorkDay ? Layout.workHelp : WorkDayInput.unavailable.message)
                }
                Button(DayReportText.preview) {
                    report = .init(snapshot: data, version: version, needsCatalog: needsCatalog)
                }
                .mistPrimaryAction()
                .disabled(!data.hasTasks)
                .help(data.hasTasks ? DayReportText.scope : Layout.empty)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: Layout.footer)
        }
    }

    private func checkReview(_ item: PlanItem, version: UUID) throws {
        try validateDay()
        guard !saving, !model.inProgress, !model.omniWrites.busy, !model.calendarSync.busy,
              store.issue == nil, version == store.generation,
              try closingList(includeHierarchy: false).summary.remainingToday.contains(item)
        else { throw Layout.changed }
    }

    private func openReview(_ item: PlanItem, part: PlanSchedulePart, version: UUID) {
        do {
            try checkReview(item, version: version)
            error = nil
            message = nil
            missed = try MissedPartReview(item: item, partID: part.id, day: today, version: version, now: .now)
        } catch { self.error = error.localizedDescription }
    }

    private func resolve(_ review: MissedPartReview, choice: MissedPartReview.Choice) throws {
        try checkReview(review.item, version: review.version)
        guard missed?.id == review.id else { throw Layout.changed }
        if case .later = choice { missed = nil; return }
        if let focus = model.focusSession {
            let span = PlanWorkSpan(start: review.interval.start, end: review.interval.end)
            if focus.taskID == review.item.id, focus.conflicts(with: .init(kind: .manual, spans: [span])) {
                throw WorkLogUI.unfinished
            }
            if case .partial(let added?) = choice, focus.conflicts(with: .init(kind: .manual, spans: [added])) {
                throw WorkLogUI.unfinished
            }
        }
        let now = Date.now
        let updated = try store.resolveMissedPart(review, choice: choice, omniEnabled: model.omniEnabled, now: now)
        missed = nil
        guard updated.isUnfinished else {
            message = Layout.completed(updated)
            return
        }
        let decision = DayClosingDecision(item: updated, now: now, settings: store.preferences.effectiveCapacity,
                                          catalog: catalog)
        if let reason = decision.exclusion {
            message = Layout.savedPrefix + reason
            return
        }
        message = Layout.reviewed
        smartBatch = SmartBatchInput(source: .evening, day: max(tomorrow, PlanPolicy.calendar.startOfDay(for: now)),
                                     version: store.generation, omniEnabled: model.omniEnabled, items: [updated],
                                     now: now, settings: store.preferences.effectiveCapacity, catalog: catalog)
    }

    private func openClosing(_ candidates: [PlanItem], version: UUID, hierarchy: PlannerListHierarchy) {
        do {
            try validateDay()
            guard version == store.generation, !candidates.isEmpty, tomorrow > today,
                  candidates.count <= PlanPolicy.maxItems else { throw Layout.changed }
            error = nil
            message = nil
            smartBatch = SmartBatchInput(source: .evening, day: tomorrow, version: version,
                                         omniEnabled: model.omniEnabled, items: candidates,
                                         settings: store.preferences.effectiveCapacity, catalog: catalog,
                                         hierarchy: hierarchy)
            Desktop.log.info("Day closing reservation preview requested, candidates=\(candidates.count)")
        } catch { self.error = error.localizedDescription }
    }

    private func preview(_ items: [PlanItem], to day: Date) {
        error = nil
        do {
            try validateDay()
            let choices = items.filter { $0.origin == .omniFocus }.map { ($0, day) }
            batch = try OmniBatch(choices: choices, filter: filter, store: store)
        } catch { self.error = error.localizedDescription }
    }

    private func complete(_ request: OmniEveningCompletion) {
        guard !saving else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try validateDay()
                let form = try request.draft(store: store)
                let result = try await model.omniWrites.apply(form, store: store, sync: model.omniRefresh,
                    preferences: { model.extensions }, writer: .init(), reader: .init(), links: model.verifiedOmniLinks)
                switch result {
                case .saved: message = Layout.verified
                case .needsRefresh(let warning): error = warning
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func statBlock(_ title: String, _ value: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: Layout.statGap) {
            Text(title).font(.caption).foregroundStyle(Ink.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(tone)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func markDone(_ item: PlanItem) {
        error = nil
        do {
            try validateDay()
            let next = try PlanWorkflow.updating(item, status: .done)
            try store.save(next, replacing: item)
            message = Layout.completed(item)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func moveSingle(_ item: PlanItem, to target: Date?, reason: String) {
        error = nil
        message = nil
        do {
            try validateDay()
            guard SmartBatchInput.movable(item), store.items.contains(item) else { throw PlanArchivePolicy.stale }
            if let target {
                try PlanPolicy.validateDate(target)
                let day = PlanPolicy.calendar.startOfDay(for: target)
                var next = item
                next.planned = day
                let list = try closingList(includeHierarchy: true)
                guard list.summary.movable.contains(item) else { throw Layout.changed }
                pending = MoveDraft(version: store.generation, filter: filter, target: day,
                                    changes: [item.id: day], updates: [(item, next, reason)],
                                    hierarchy: list.hierarchy, skipped: .zero, single: true)
                return
            }
            _ = try store.quickMove(item, to: target, reason: reason, version: store.generation)
            message = Layout.removed
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func moveAllRemaining(to target: Date?, reason: String) {
        error = nil
        message = nil
        do {
            try PlanPolicy.validateDate(target)
            let list = try closingList(includeHierarchy: target != nil)
            let day = target.map(PlanPolicy.calendar.startOfDay)
            let limits = try GanttDateBounds.Index(timeBlocks: store.items, catalog: store.catalog)
            var updates = [MoveDraft.Update](), changes = [UUID: Date]()
            var skipped = 0
            let eligible = list.summary.movable(to: day)
            let retained = day == nil ? list.summary.movable.count - eligible.count : .zero
            for item in eligible {
                if let day, limits.conflicts(item, on: day) {
                    skipped += 1
                    continue
                }
                var next = item
                next.planned = day
                if let day { changes[item.id] = day }
                else { next.plannedClock = nil }
                updates.append((item, next, reason))
            }
            guard !updates.isEmpty else {
                if retained > .zero { message = Layout.retained(retained) }
                error = skipped > .zero ? Layout.conflicts : nil
                return
            }
            let draft = MoveDraft(version: store.generation, filter: filter, target: day,
                                  changes: changes, updates: updates, hierarchy: list.hierarchy,
                                  skipped: skipped, retained: retained)
            if day == nil { commit(draft) }
            else { pending = draft }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func movePreview(_ draft: MoveDraft, to target: Date) -> some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(draft.single ? Layout.single : Layout.preview).font(.title3.weight(.semibold))
                Spacer()
                Button(Layout.cancel) {
                    pending = nil
                    error = nil
                }.keyboardShortcut(.cancelAction)
            }
            Text(Layout.target(target, count: draft.updates.count)).foregroundStyle(Ink.secondary)
            MoveCapacityPreview(store: store, omniEnabled: model.omniEnabled, changes: draft.changes,
                                version: draft.version, skipped: draft.skipped, applyTitle: Layout.confirm,
                                omit: { omit($0, from: draft) }) {
                guard pending?.id == draft.id else { return }
                commit(draft)
            }.id(draft.id)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    // A skipped parent is only context. It must never return to
                    // the changes sent to the capacity check or the store.
                    let valid = draft.version == store.generation && draft.filter == filter &&
                        draft.zone == .current && store.issue == nil
                    PlannerTaskRows(draft.updates.map { $0.before }, hierarchy: valid ? draft.hierarchy : .empty,
                                    item: \.self, locked: true) { item in
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            Text(verbatim: item.title)
                            Text(MoveCapacityPreview.timing(for: item, target: target, catalog: catalog))
                                .font(.caption).foregroundStyle(Ink.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(PlannerLayout.margin)
    }

    private func omit(_ ids: Set<UUID>, from draft: MoveDraft) {
        guard pending?.id == draft.id, !ids.isEmpty, ids.isSubset(of: draft.changes.keys),
              draft.zone == .current, draft.version == store.generation else { return }
        let updates = draft.updates.filter { !ids.contains($0.before.id) }
        guard !updates.isEmpty else { return }
        error = nil
        pending = MoveDraft(version: draft.version, filter: draft.filter, target: draft.target,
                            changes: draft.changes.filter { !ids.contains($0.key) },
                            updates: updates, hierarchy: draft.hierarchy, skipped: draft.skipped + ids.count)
    }

    private func commit(_ draft: MoveDraft) {
        error = nil
        do {
            try validateDay()
            guard draft.zone == .current, draft.filter == filter else { throw PlanArchivePolicy.stale }
            if draft.single {
                guard let target = draft.target, let entry = draft.updates.first,
                      draft.changes == [entry.before.id: target] else { throw PlanArchivePolicy.stale }
                try store.quickMove(entry.before, to: target, reason: entry.reason, version: draft.version)
                pending = nil
                message = Layout.moved(target)
                Desktop.log.info("Committed checked local day wrap-up move")
                return
            }
            try store.commitBatch(draft.updates, version: draft.version)
            pending = nil
            let msg = Layout.committed(draft.updates.count, skipped: draft.skipped)
                + (draft.retained > .zero ? Layout.retained(draft.retained) : "")
            message = msg
            Desktop.log.info("Committed local day wrap-up batch")
            if draft.skipped == .zero && draft.retained == .zero { finish(msg) }
        } catch {
            self.error = error.localizedDescription
            Desktop.log.warning("Rejected local day wrap-up batch")
        }
    }
}
