import SwiftUI
import IsleCore
import OSLog

struct WeekScheduleView: View {
    private enum Layout {
        static let sidebar: CGFloat = 270, rowHeight: CGFloat = 60, cellHeight: CGFloat = 55
        static let reason = "统一改期原因（必填）"
        static let hint = "首次跨周排期时保留调整前的周快照。仅修改纸屿本机计划。"
        static let sameWeek = "只调整下周已有任务，不更改周快照。仅修改纸屿本机计划。"
        static let instruction = "勾选后点日期，或拖动任务到日期"
        static let selection = "还有选中任务未安排。点下周日期安排，或取消选择。"
        static let empty = "当天没有待办"
        static let undo = "撤回本次调整"
        static let reset = "重置"
        static let changed = "查看调整"
        static let timeline = "返回按日查看"
        static let reasonLabel = "改期原因"
        static let explanation = "下周数量包含临时工作，已完成、已取消及来源失联的任务不计入。"
        static let preview = "预览排期", apply = "确认应用", back = "返回调整"
        static let deadline = "截止 ", conflict = "时间受限", extra = "临时", locked = "改期已满"
        static let pinned = "已固定", pinnedHelp = "已固定的任务保留原排期"
        static let reasonRequired = "填写统一改期原因后可确认应用。"
        static let changedDraft = "排期或原因已变化，请核对后重新确认。"
        static let invalidScope = "待排任务已变化或离开工作范围。请重置排期后重新选择。"
        static let lines = 1, pathDepth = 2
        static func conflicts(_ count: Int) -> String { "\(count) 项受开始时刻、延后或截止限制。请改选日期或移出本次调整。" }
        static func saved(_ count: Int) -> String { "已调整 \(count) 项排期。" }
        static let error = "排期不可用"
        static let dateFormat = "%d/%d"
        static let log = Logger(subsystem: Policy.subsystem, category: "plan-schedule")

        static func date(_ date: Date) -> String {
            let cal = PlanPolicy.calendar
            return String(format: dateFormat, cal.component(.month, from: date), cal.component(.day, from: date))
        }
    }

    private struct Query: Sendable, Equatable {
        let version: UUID
        let start: Date
        let omniEnabled: Bool
        let zone = TimeZone.current
    }

    private let query: Query
    private let store: PlanStore
    @Binding private var draft: WeekScheduleDraft
    private let commit: ([UUID: Date], String) throws -> Void
    @UIState private var loaded: Query?
    @UIState private var schedule: WeekSchedule?
    @UIState private var focus: Date?
    @UIState private var target: Date?
    @UIState private var session = UUID()
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var changedOnly = false
    @UIState private var confirming = false
    @UIState private var inspection: MoveCapacity?

    init(store: PlanStore, start: Date, omniEnabled: Bool, draft: Binding<WeekScheduleDraft>,
         commit: @escaping ([UUID: Date], String) throws -> Void) {
        self.store = store
        query = Query(version: store.generation, start: start, omniEnabled: omniEnabled)
        _draft = draft
        self.commit = commit
    }

    var body: some View {
        Group {
            if loaded != query {
                ProgressView().controlSize(.small)
            } else if let schedule, let page = try? schedule.preview(draft) {
                VStack(spacing: .zero) {
                    if confirming && !page.changed.isEmpty {
                        WeekScheduleReview(board: schedule, page: page, changes: draft.changes,
                                           inspection: inspection?.changes == draft.changes ? inspection : nil) { row, day in
                            if let day {
                                if perform({ try schedule.assigning([row.id], to: day, draft: draft) }) { focus = day }
                            } else {
                                clear()
                                draft.changes.removeValue(forKey: row.id)
                            }
                            if draft.changes.isEmpty { confirming = false; changedOnly = false }
                        }
                    } else {
                        HStack(spacing: .zero) {
                            waiting(page, hierarchy: schedule.hierarchy)
                                .frame(width: Layout.sidebar)
                            Divider()
                            nextWeek(schedule, page)
                        }
                    }
                    Divider()
                    controls(schedule, page)
                }
            } else {
                VStack {
                    BlankState(symbol: "calendar.badge.exclamationmark", title: Layout.error,
                               detail: issue ?? Layout.invalidScope)
                    if draft.dirty { Button(Layout.reset, action: reset) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .task(id: query) { await load(query) }
    }

    private func load(_ request: Query) async {
        guard request.version == store.generation else { return }
        confirming = false
        let catalog = request.omniEnabled ? store.catalog : nil
        let work = Task.detached(priority: .userInitiated) { [
            items = store.items, scope = store.preferences.workScope, constraints = store.catalog
        ] in
            try WeekSchedule(items: items, start: request.start, workScope: scope, catalog: catalog,
                             constraintCatalog: constraints, includeHierarchy: true)
        }
        do {
            let value = try await withTaskCancellationHandler(operation: { try await work.value },
                                                              onCancel: { work.cancel() })
            guard !Task.isCancelled, request.version == store.generation else { return }
            schedule = value
            session = UUID()
            focus = draft.changes.values.min() ?? value.days.first
            if loaded?.start != request.start { notice = nil }
            issue = nil
        } catch {
            guard !Task.isCancelled, request.version == store.generation else { return }
            schedule = nil
            issue = error.localizedDescription
            Layout.log.error("Cannot prepare weekly schedule")
        }
        loaded = request
    }

    private func waiting(_ page: WeekSchedule.Preview, hierarchy: PlannerListHierarchy) -> some View {
        VStack(spacing: .zero) {
            HStack {
                Text("本周未完成 · \(page.waiting.count)").font(.headline)
                Spacer()
                Button(draft.selected.isEmpty ? "全选" : "取消选择") {
                    clear()
                    draft.selected = draft.selected.isEmpty ? page.selectable : []
                }
                .foregroundStyle(Ink.accent).buttonStyle(.plain).font(.callout).disabled(page.selectable.isEmpty)
            }
            .frame(height: PlannerLayout.stripHeight).padding(.horizontal, PlannerLayout.gap)
            .padding(.vertical, MistLayout.verticalInset)
            Divider()
            if page.waiting.isEmpty {
                Text("没有待安排的任务").font(.callout).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: MistLayout.compact) {
                        PlannerTaskRows(page.waiting, hierarchy: hierarchy, item: \.item,
                                        locked: !draft.selected.isEmpty) { row in
                            let selected = draft.selected.contains(row.id)
                            Toggle(isOn: Binding(get: { draft.selected.contains(row.id) }, set: { checked in
                                clear()
                                if checked { draft.selected.insert(row.id) } else { draft.selected.remove(row.id) }
                            })) {
                                title(row)
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, MistLayout.interval)
                            .frame(height: Layout.rowHeight)
                            .background(selected ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .disabled(row.locked)
                            .draggable(transfer(row))
                        }
                    }.padding(MistLayout.gap)
                }
            }
        }
        .background(Ink.sidebar)
    }

    private func nextWeek(_ index: WeekSchedule, _ page: WeekSchedule.Preview) -> some View {
        let day = focus ?? index.days.first
        let reviewing = changedOnly && !page.changed.isEmpty
        let rows = reviewing ? page.changed : (day.flatMap { page.byDay[$0] } ?? [])
        return VStack(spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                Text("下周待办").font(.headline).help(Layout.explanation)
                Text(draft.selected.isEmpty ? Layout.instruction : "已选 \(draft.selected.count) 项，点击日期安排")
                    .font(.callout).foregroundStyle(draft.selected.isEmpty ? Ink.secondary : Ink.accent)
                    .lineLimit(1)
                Spacer(minLength: .zero)
                if !page.changed.isEmpty {
                    Button(reviewing ? Layout.timeline : Layout.changed + " · \(page.changed.count)") {
                        changedOnly = !reviewing
                    }.font(.callout).buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
            }.frame(height: PlannerLayout.stripHeight)
            HStack(spacing: MistLayout.verticalInset) {
                ForEach(index.days, id: \.self) { date in
                    dayButton(date, count: page.byDay[date]?.count ?? .zero,
                              active: !reviewing && day == date, index: index)
                }
            }
            if rows.isEmpty {
                Text(Layout.empty).font(.callout).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: MistLayout.compact) {
                        if reviewing {
                            // Keep the target day order when a child and its
                            // parent were assigned to different dates.
                            ForEach(index.days, id: \.self) { date in
                                if let changes = page.changedByDay[date] { plannedRows(changes, index) }
                            }
                        } else {
                            plannedRows(rows, index)
                        }
                    }
                }.id(reviewing ? nil : day)
            }
        }
        .padding(.horizontal, PlannerLayout.gap).padding(.vertical, MistLayout.verticalInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func plannedRows(_ rows: [WeekSchedule.Row], _ index: WeekSchedule) -> some View {
        PlannerTaskRows(rows, hierarchy: index.hierarchy, item: \.item) { row in
            planned(row, index)
        }
    }

    private func dayButton(_ date: Date, count: Int, active: Bool, index: WeekSchedule) -> some View {
        let highlighted = active || target == date
        return Button {
            if !draft.selected.isEmpty {
                perform { try index.assigning(draft.selected, to: date, draft: draft) }
            }
            changedOnly = false
            focus = date
        } label: {
            VStack(spacing: MistLayout.verticalInset) {
                Text(PlanCalendarLayout.weekday(date) + " " + Layout.date(date)).font(.caption)
                Text("\(count) 项").font(.callout.weight(.medium))
            }
            .lineLimit(1).monospacedDigit()
            .foregroundStyle(highlighted ? Ink.accent : Ink.primary)
            .frame(maxWidth: .infinity).frame(height: Layout.cellHeight)
            .background(highlighted ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay {
                if target == date {
                    RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.accent, lineWidth: MistLayout.separator)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(Layout.explanation)
        .dropDestination(for: WeekScheduleTransfer.self) { payloads, _ in
            let applied = perform { try index.drop(payloads, session: session, on: date, draft: draft) }
            if applied { focus = date; changedOnly = false }
            return applied
        } isTargeted: { over in
            if over { target = date } else if target == date { target = nil }
        }
    }

    private func transfer(_ row: WeekSchedule.Row) -> WeekScheduleTransfer {
        WeekScheduleTransfer(session: session, task: row.id, from: draft.changes[row.id] ?? row.day)
    }

    private func title(_ row: WeekSchedule.Row) -> some View {
        var fields = [Layout.date(row.day)]
        if let day = draft.changes[row.id] { fields[.zero] += " → " + Layout.date(day) }
        fields.append(row.status.label)
        if row.extra { fields.append(Layout.extra) }
        fields.append(row.origin.label)
        if row.locked { fields.append(row.pinned ? Layout.pinned : Layout.locked) }
        let detail = fields.joined(separator: PlanCalendarLayout.separator)
        let conflict = draft.changes[row.id].map { row.conflicts(on: $0) } ?? false
        let path = row.project?.path.suffix(Layout.pathDepth).joined(separator: PlanPolicy.separator)
        let due = row.due.map { Layout.deadline + Layout.date($0) }
        let lockReason = row.pinned ? Layout.pinnedHelp : PlanArchivePolicy.historyFull.message
        let help = [row.title, row.project?.fullName, detail, row.due.map(WeekPolicy.key),
                    row.locked ? lockReason : nil].compactMap { $0 }
        return VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text(verbatim: row.title)
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: path ?? PlanGroup.project.unassigned).truncationMode(.middle)
                if conflict || due != nil {
                    Text(verbatim: conflict ? Layout.conflict : (due ?? PlanCalendarLayout.valueMissing))
                        .foregroundStyle(conflict ? Color.red : Ink.secondary).fixedSize()
                }
            }.font(.caption).foregroundStyle(Ink.secondary)
            Text(verbatim: detail).font(.caption).foregroundStyle(Ink.secondary)
        }
        .lineLimit(Layout.lines)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        .help(help.joined(separator: PlanCalendarLayout.separator))
    }

    private func planned(_ row: WeekSchedule.Row, _ index: WeekSchedule) -> some View {
        let changed = draft.changes[row.id] != nil
        return HStack(spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: row.locked ? "lock" : "line.3.horizontal")
                    .foregroundStyle(Ink.secondary).accessibilityHidden(true)
                title(row)
            }
            .draggable(transfer(row))
            if changed {
                IconButton("arrow.uturn.backward", Layout.undo) {
                    clear()
                    draft.changes.removeValue(forKey: row.id)
                    if draft.changes.isEmpty { changedOnly = false }
                }
            }
            Menu {
                ForEach(index.days, id: \.self) { day in
                    Button(PlanCalendarLayout.weekday(day) + " " + Layout.date(day)) {
                        if perform({ try index.assigning([row.id], to: day, draft: draft) }) { focus = day }
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("调整日期").disabled(row.locked)
        }
        .padding(.horizontal, MistLayout.interval).frame(height: Layout.rowHeight)
        .background(changed ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func controls(_ index: WeekSchedule, _ page: WeekSchedule.Preview) -> some View {
        let incoming = page.changed.contains { $0.day < (index.days.first ?? index.start) }
        let hint = incoming || page.changed.isEmpty ? Layout.hint : Layout.sameWeek
        let reviewed = draft
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                TextField(Layout.reason, text: Binding(get: { draft.reason }, set: { value in
                    // AppKit may echo an empty value after rejecting a paste.
                    // Keep the validation message until the next actual edit.
                    guard !draft.reasonRejected || !value.isEmpty || !draft.reason.isEmpty else { return }
                    clear()
                    draft.editReason(value)
                })).accessibilityLabel(Layout.reasonLabel)
                if confirming {
                    Button(Layout.back) { clear(); confirming = false }
                } else {
                    Button(Layout.reset, action: reset).disabled(!draft.dirty && issue == nil)
                    Button(Layout.preview + " · \(draft.changes.count)") {
                        clear()
                        inspection = nil
                        confirming = true
                        Layout.log.info("Weekly preview opened, changes=\(page.changed.count), conflicts=\(page.conflicts.count)")
                    }
                    .themedPrimary().disabled(draft.changes.isEmpty || !draft.selected.isEmpty)
                }
            }
            if confirming {
                MoveCapacityPreview(store: store, omniEnabled: query.omniEnabled, changes: reviewed.changes,
                                    version: query.version, skipped: .zero,
                                    applyTitle: Layout.apply + PlanCalendarLayout.separator + String(reviewed.changes.count),
                                    enabled: reviewed.canApply && page.conflicts.isEmpty,
                                    omit: { ids in
                                        guard reviewed == draft else { issue = Layout.changedDraft; return }
                                        clear()
                                        draft.changes = reviewed.changes.filter { !ids.contains($0.key) }
                                        if draft.changes.isEmpty { confirming = false; changedOnly = false }
                                    }, checked: { inspection = $0 }) {
                    guard reviewed == draft else { issue = Layout.changedDraft; return }
                    save(index)
                }
            }
            if let issue = draft.reasonRejected ? PlanArchivePolicy.reason.message : issue {
                Text(issue).foregroundStyle(.red).lineLimit(1).help(issue)
            } else if !draft.selected.isEmpty && !draft.changes.isEmpty {
                Text(Layout.selection).foregroundStyle(Ink.secondary)
            } else if !page.conflicts.isEmpty {
                Text(Layout.conflicts(page.conflicts.count)).foregroundStyle(.red)
            } else {
                Text(notice ?? (confirming && !draft.canApply ? Layout.reasonRequired : hint))
                    .foregroundStyle(Ink.secondary).lineLimit(Layout.lines)
            }
        }
        .font(.callout).padding(.horizontal, PlannerLayout.gap).padding(.vertical, MistLayout.interval)
    }

    private func clear() { issue = nil; notice = nil }

    private func reset() {
        if schedule != nil { clear() }
        confirming = false
        draft = WeekScheduleDraft()
        changedOnly = false
    }

    @discardableResult
    private func perform(_ update: () throws -> WeekScheduleDraft) -> Bool {
        clear()
        do { draft = try update(); return true }
        catch {
            issue = error.localizedDescription
            Layout.log.warning("Weekly assignment rejected")
            return false
        }
    }

    private func save(_ index: WeekSchedule) {
        guard confirming, loaded == query, query.version == store.generation, query.zone == .current else {
            issue = PlanArchivePolicy.stale.message
            return
        }
        var pending = draft
        let count = pending.changes.count
        do {
            try index.apply(&pending, commit: commit)
            draft = pending
            changedOnly = false
            confirming = false
            notice = Layout.saved(count)
            issue = nil
            Layout.log.info("Weekly schedule applied, count \(count, privacy: .public)")
        } catch {
            issue = error.localizedDescription
            Layout.log.error("Weekly schedule commit failed")
        }
    }
}
