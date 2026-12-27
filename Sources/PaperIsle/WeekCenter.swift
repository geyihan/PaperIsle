import SwiftUI
import IsleCore
import OSLog

/// Keep the full draft only for conflict detection. The writing panel
/// receives a single field and cannot update a saved snapshot.
struct WeekWriting: Identifiable {
    let id = UUID()
    private let field: WeekNotes.Field
    private let original: WeekNotes
    private let start: Date
    private let version: UUID
    private let zone = TimeZone.current
    var text: String { original[keyPath: field.key] }

    @MainActor init(field: WeekNotes.Field, notes: WeekNotes, start: Date, version: UUID, store: PlanStore) throws {
        try WeekPolicy.validate(start)
        try field.validate(notes[keyPath: field.key], allowEmpty: false)
        try store.checkRevision(version)
        self.field = field
        self.original = notes
        self.start = start
        self.version = version
    }

    func matches(notes: WeekNotes, start: Date, version: UUID) -> Bool {
        self.start == start && self.version == version && zone == TimeZone.current && original == notes
    }

    @MainActor func applying(_ result: String, notes: WeekNotes, start: Date, version: UUID,
                             store: PlanStore) throws -> WeekNotes {
        guard matches(notes: notes, start: start, version: version) else { throw AppleWritingUI.stale }
        try field.validate(result, allowEmpty: false)
        guard result != text else { throw AppleWritingUI.unchanged }
        try store.checkRevision(version)
        var next = notes
        next[keyPath: field.key] = result
        return next
    }
}

/// The calendar's original-date review and a saved weekly inventory have
/// different time bases. This sheet always follows the selected scheduling week.
struct WeekCenter: View {
    enum Tab: String, CaseIterable {
        case review = "周复盘", followUp = "跟进", schedule = "下周排期", history = "历史统计"
    }

    private enum Layout {
        static let width: CGFloat = 836, height: CGFloat = 496
        static let inset: CGFloat = 14, gap: CGFloat = 10, small: CGFloat = 4
        static let header: CGFloat = 54, strip: CGFloat = 32
        static let archive = "已保存的周复盘"
        static let find = "查找复盘"
        static let report = "生成周报…"
        static let reportHelp = "用已保存的整周快照生成 Markdown 周报。"
        static let pendingSchedule = "应用或重置下周排期后，可生成周报。"
        static let pendingNotes = "保存修改后的复盘文字即可生成周报。"
        static let reload = "重新载入本机计划，保留无冲突的草稿"
        static let reloadError = "未能重新载入本机计划"
        static let loaded = "已重新载入"
        static let scope = "整周 · 全部来源 · 不受工作范围和日历筛选影响"
        static let scheduleScope = "工作范围内 · 全部来源 · 不受日历临时筛选影响"
        static let followArchive = "快照中的任务 · 按当前状态跟进"
        static let followLive = "所选周排期 · 按当前状态跟进"
        static let range = " – "
        static let toggled = "已标记完成", reopened = "已重新打开", undo = "撤销"
        static let restored = "已恢复原进度", updated = "已更新当前任务", removed = "已移除当前任务"
        static let actionError = "无法更新当前任务"
        static let acknowledge = "知道了"
        static let unsaved = "尚有未保存的复盘或排期"
        static let noSnapshot = "未保存快照"
        static let discard = "放弃未保存的内容？"
        static let discardDetail = "未保存的复盘文字和未应用的排期会丢失。已保存的快照和计划不受影响。"
        static let discardAction = "放弃更改"
        static let confirmDelete = "删除本周快照和复盘文字？"
        static let deletion = "删除后只能根据当前任务重新保存。实时计划和改期历史保留。"
        static let save = "保存周快照"
        static let update = "保存复盘文字"
        static let remove = "删除周复盘"
        static let saved = "已保存周复盘"
        static let deleted = "已删除周复盘"
        static let snapshotHelp = "固定当前整周的任务和完成率。以后仍可编辑总结、问题和改进事项。"
        static let stale = "计划已变更，请关闭后重新打开周复盘。"
        static let failure = "无法载入这周的计划"
    }

    private struct Request: Equatable {
        let start: Date
        let version: UUID
    }

    private struct Comparison: Sendable {
        let week: WeekSnapshot
        let previous: WeekSnapshot?
        let previousSaved: Bool
    }

    private struct Report: Identifiable {
        let id: UUID
        let input: WeekReportInput
    }

    private enum Exit { case close, move(Date, Tab, UUID? = nil) }

    @ObservedObject private var model: Workspace
    private let onNote: (ReportTransfer) -> Void
    @ObservedObject private var store: PlanStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @UIState private var start: Date
    @UIState private var version: UUID
    @UIState private var tab: Tab
    @UIState private var notes: WeekNotes
    @UIState private var writing: WeekWriting?
    @UIState private var schedule = WeekScheduleDraft()
    @UIState private var rendered: Request?
    @UIState private var comparison: Comparison?
    @UIState private var pending: Exit?
    @UIState private var deleting = false
    @UIState private var problem: String?
    @UIState private var notice: String?
    @UIState private var reloadIssue: String?
    @UIState private var refreshID = UUID()
    @UIState private var showingArchive = false
    @UIState private var report: Report?
    @UIState private var review: ReviewInput?
    @UIState private var reportDraft: ReportTransfer?
    @UIState private var choice = WeekFollowSelection()
    @UIState private var category = WeekReviewView.Category.all
    @UIState private var editing: PlanItem?
    @UIState private var receipt: PlanStore.FollowUpUndo?
    @UIState private var taskIssue: String?
    @UIState private var taskNotice: String?

    init(model: Workspace, focus: Date, tab: Tab = .review, review: ReviewInput? = nil, onNote: @escaping (ReportTransfer) -> Void) {
        let date = (try? PlanPolicy.validateDate(focus)) == nil ? Date.now : focus
        let monday = PlanFilter(scope: .week, focus: date).interval.start
        let store = model.plans
        self.model = model
        self.onNote = onNote
        _review = UIState(initialValue: review)
        self.store = store
        _start = UIState(initialValue: monday)
        _version = UIState(initialValue: store.generation)
        _tab = UIState(initialValue: tab)
        _notes = UIState(initialValue: store.weeks.first(where: { $0.start == monday })?.notes ?? WeekNotes())
    }

    private var saved: WeekSnapshot? { store.weeks.first { $0.start == start } }
    private var edited: Bool { notes != (saved?.notes ?? WeekNotes()) }
    private var dirty: Bool { edited || schedule.dirty }
    private var request: Request { Request(start: start, version: version) }
    private var stale: Bool { version != store.generation || store.issue != nil }

    var body: some View {
        VStack(spacing: .zero) {
            header
            Divider()
            HStack(spacing: Layout.gap) {
                if tab == .followUp {
                    Text(saved == nil ? Layout.followLive : Layout.followArchive).foregroundStyle(Ink.secondary)
                    if let taskNotice { Text(taskNotice).foregroundStyle(Ink.accent) }
                    if let receipt, receipt.version == version, !stale {
                        Button(Layout.undo) { undo(receipt) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                            .help("撤销“\(receipt.title)”的进度修改")
                            .disabled(schedule.contains(receipt.id))
                    }
                } else {
                    Text(tab == .schedule ? Layout.scheduleScope : Layout.scope).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if dirty { Text(Layout.unsaved).foregroundStyle(Ink.accent) }
                if notice == Layout.loaded { Text(Layout.loaded).foregroundStyle(Ink.secondary) }
                if let saved {
                    Text("快照 · " + saved.savedAt.formatted(TaskPanelLayout.date))
                        .foregroundStyle(Ink.secondary)
                } else {
                    Text(Layout.noSnapshot).foregroundStyle(Ink.secondary)
                }
            }
            .font(.callout).lineLimit(1)
            .padding(.horizontal, Layout.inset).frame(height: Layout.strip)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.sheet)
        }
        .frame(width: Layout.width, height: Layout.height)
        .mistSheet().foregroundStyle(Ink.primary)
        // Read the presented session in the parent body so SwiftUI refreshes
        // the sheet's live validation closure when the session changes.
        .interactiveDismissDisabled(writing != nil || dirty)
        .task(id: request) { await prepare(request) }
        .sheet(item: $writing) { session in
            AppleWritingSheet(context: .weekly, text: session.text,
                              isCurrent: { isCurrent(session) }, apply: { try applyWriting($0, to: session) })
        }
        .onChange(of: appleWritingEnabled) { _, enabled in if !enabled { writing = nil } }
        .sheet(item: $review, onDismiss: forwardDraft) { input in
            PeriodSheet(model: model, input: .review(input), scope: input.context, book: input.book,
                        onStage: { try receive($0, input: input) }) { draft in
                reportDraft = draft
                review = nil
            }.paperTint()
        }
        .sheet(item: $report, onDismiss: forwardDraft) { request in
            PlanReportSheet(model: model, week: request.input, version: request.id) { draft in
                reportDraft = draft
                report = nil
            }.paperTint()
        }
        .sheet(item: $editing) { item in
            PlanEditor(model: model, item: item, original: item, canReveal: !dirty) { changed in
                editing = nil
                didUpdateTask(changed == nil ? Layout.removed : Layout.updated)
            }.paperTint()
        }
        .alert(Layout.actionError, isPresented: Binding(
            get: { taskIssue != nil }, set: { if !$0 { taskIssue = nil } }
        )) { Button(Layout.acknowledge) { taskIssue = nil } } message: { Text(taskIssue ?? "") }
        .alert(Layout.discard, isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            Button(Layout.discardAction, role: .destructive) { proceed(action) }
            Button(PlannerLayout.cancel, role: .cancel) {}
        } message: { _ in Text(Layout.discardDetail) }
        .alert(Layout.confirmDelete, isPresented: $deleting) {
            Button(Layout.remove, role: .destructive) { remove() }
            Button(PlannerLayout.cancel, role: .cancel) {}
        } message: { Text(Layout.deletion) }
        .alert(Layout.reloadError, isPresented: Binding(
            get: { reloadIssue != nil }, set: { if !$0 { reloadIssue = nil } }
        )) { Button(Layout.acknowledge) { reloadIssue = nil } } message: { Text(reloadIssue ?? "") }
    }

    private var header: some View {
        HStack(spacing: Layout.gap) {
            Picker("周计划工具", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.navigationSegments().fixedSize()
            Spacer(minLength: .zero)
            HStack(spacing: Layout.small) {
                arrow(WeekPolicy.prior, icon: "chevron.left", label: "上一周")
                period
                arrow(WeekPolicy.next, icon: "chevron.right", label: "下一周")
            }
            Button("本周") { navigate(.move(PlanFilter().interval.start, tab)) }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
            Button { showingArchive.toggle() } label: {
                Label(Layout.find, systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(.plain).fixedSize().foregroundStyle(Ink.accent)
            .help(Layout.archive).disabled(store.weeks.isEmpty || stale)
            .popover(isPresented: $showingArchive, arrowEdge: .bottom) {
                WeekArchiveView(snapshots: store.weeks, selected: start) { date in
                    showingArchive = false
                    navigate(.move(date, .review))
                }.id(version).paperTint()
            }
            IconButton("arrow.clockwise", Layout.reload, action: reload).disabled(stale)
            Spacer(minLength: .zero)
            Button("完成") { navigate(.close) }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Layout.inset).frame(height: Layout.header)
    }

    private var period: some View {
        let filter = PlanFilter(scope: .week, focus: start)
        let last = filter.dates.last ?? start
        let sameYear = WeekPolicy.calendar.isDate(start, equalTo: last, toGranularity: .year)
        let label = sameYear ? filter.title : WeekPolicy.key(start) + Layout.range + WeekPolicy.key(last)
        return Text(label).fontWeight(.medium).monospacedDigit().lineLimit(1).help(filter.title)
    }

    private func arrow(_ offset: Int, icon: String, label: String) -> some View {
        let target = WeekPolicy.shift(start, by: offset)
        return IconButton(icon, label) {
            if let target { navigate(.move(target, tab)) }
        }.disabled(target == nil)
    }

    @ViewBuilder private var content: some View {
        if stale {
            Text(Layout.stale).foregroundStyle(.red)
        } else if tab == .schedule {
            let enabled = model.omniEnabled
            WeekScheduleView(store: store, start: start, omniEnabled: enabled, draft: $schedule) { changes, reason in
                guard enabled == model.omniEnabled else { throw PlanArchivePolicy.stale }
                try store.reschedule(start: start, changes: changes, reason: reason, version: version, omniEnabled: enabled)
                version = store.generation
                problem = nil
                notice = nil
            }.id(refreshID)
        } else if rendered == request, let comparison {
            if tab == .followUp {
                WeekFollowUpView(week: comparison.week, archived: saved != nil, items: store.items,
                                 version: version, draft: schedule, choice: $choice, edit: edit, toggle: toggle)
            } else if tab == .history {
                WeekHistoryView(start: start, snapshots: store.weeks, live: comparison.week) { date in
                    navigate(.move(date, .review))
                } follow: { task in
                    navigate(.move(task.latestWeek, .followUp, task.id))
                }
                .id(version)
            } else {
                VStack(spacing: .zero) {
                    if model.omniEnabled {
                        ProjectReviewButton(model: model).disabled(edited || schedule.dirty)
                    }
                    WeekReviewView(week: comparison.week, previous: comparison.previous,
                                   previousSaved: comparison.previousSaved, notes: $notes,
                                   category: $category, anchor: choice.id, write: openWriting) { id in
                        choice = .showing(id)
                        tab = .followUp
                    }
                    Divider()
                    HStack(spacing: Layout.gap) {
                        if saved != nil {
                            IconButton("trash", Layout.remove) { deleting = true }.disabled(edited)
                        }
                        if let problem {
                            Text(problem).foregroundStyle(.red).lineLimit(2).help(problem)
                        } else if edited && saved != nil {
                            Text(Layout.pendingNotes).foregroundStyle(Ink.secondary)
                        } else if schedule.dirty && saved != nil {
                            Text(Layout.pendingSchedule).foregroundStyle(Ink.secondary)
                        } else if let notice, notice != Layout.loaded, !edited {
                            Text(notice).foregroundStyle(Ink.accent)
                        } else {
                            Text(saved == nil ? Layout.snapshotHelp : "快照已固定，修改复盘文字不会改变完成率。")
                                .foregroundStyle(Ink.secondary)
                        }
                        Spacer()
                        Button(ReviewUI.title, action: openReview)
                            .disabled(dirty || stale || start > Date.now)
                        if saved == nil || edited {
                            Button(saved == nil ? Layout.save : Layout.update) { save() }
                                .themedPrimary().fixedSize()
                        } else {
                            Button(Layout.report) { openReport() }.themedPrimary().fixedSize()
                                .help(Layout.reportHelp).disabled(dirty)
                        }
                    }
                    .padding(.horizontal, Layout.inset).padding(.vertical, Layout.gap).font(.callout)
                }
            }
        } else if rendered == request, let problem {
            BlankState(symbol: "calendar", title: Layout.failure, detail: problem)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func edit(_ row: WeekFollowUp.Row) {
        do {
            editing = try store.followUpItem(row, draft: schedule, version: version)
        } catch { taskIssue = error.localizedDescription }
    }

    private func toggle(_ row: WeekFollowUp.Row) {
        do {
            let token = try store.toggleFollowUp(row, draft: schedule, version: version)
            didUpdateTask(row.current?.status == .done ? Layout.reopened : Layout.toggled, undo: token)
        } catch { taskIssue = error.localizedDescription }
    }

    private func undo(_ token: PlanStore.FollowUpUndo) {
        do {
            try store.undoFollowUp(token, draft: schedule)
            choice.id = token.id
            didUpdateTask(Layout.restored)
        } catch { taskIssue = error.localizedDescription }
    }

    private func didUpdateTask(_ message: String, undo: PlanStore.FollowUpUndo? = nil) {
        version = store.generation
        receipt = undo
        taskNotice = message
        notice = nil
        problem = nil
    }

    private func openWriting(_ field: WeekNotes.Field) {
        guard appleWritingEnabled, tab == .review, rendered == request, !stale else { return }
        do {
            writing = try WeekWriting(field: field, notes: notes, start: start, version: version, store: store)
            problem = nil
            Desktop.log.info("Weekly writing preview opened")
        } catch {
            problem = error.localizedDescription
            Desktop.log.warning("Rejected weekly writing input")
        }
    }

    private func isCurrent(_ session: WeekWriting) -> Bool {
        appleWritingEnabled && writing?.id == session.id && tab == .review && rendered == request && !stale &&
            session.matches(notes: notes, start: start, version: version)
    }

    private func applyWriting(_ text: String, to session: WeekWriting) throws {
        guard isCurrent(session) else { throw AppleWritingUI.stale }
        notes = try session.applying(text, notes: notes, start: start, version: version, store: store)
        notice = nil
        problem = nil
        Desktop.log.info("Weekly writing result applied to draft")
    }

    private func openReview() {
        guard !stale, !dirty, review == nil, report == nil else { return }
        do {
            review = try ReviewInput(model: model, start: start)
        } catch { problem = error.localizedDescription }
    }

    private func receive(_ draft: WeekScheduleDraft, input: ReviewInput) throws {
        guard !dirty, !stale, review?.id == input.id, version == input.version,
              start == input.context.date, input.context.zone == TimeZone.current.identifier,
              !input.requiresOmni || (model.omniEnabled && !model.omniRefresh.requiresRefresh),
              !draft.selected.isEmpty, draft.changes.isEmpty else { throw ReportPolicy.stale }
        try store.checkRevision(version)
        let board = try WeekSchedule(items: store.items, start: start, workScope: store.preferences.workScope,
                                     catalog: model.omniEnabled ? store.catalog : nil,
                                     constraintCatalog: store.catalog)
        let preview = try board.preview(draft)
        guard let first = board.days.first, Date.now < first,
              !preview.waiting.contains(where: { draft.selected.contains($0.id) && $0.conflicts(on: first) })
        else { throw ReportPolicy.stale }
        schedule = draft
        tab = .schedule
        review = nil
    }

    private func openReport() {
        guard !dirty, !stale else { return }
        do {
            let input = try store.weekReport(start: start, version: version, omniEnabled: model.omniEnabled)
            problem = nil
            report = Report(id: version, input: input)
        } catch { problem = error.localizedDescription }
    }

    private func forwardDraft() {
        guard let draft = reportDraft else { return }
        reportDraft = nil
        guard !dirty, !stale else { problem = Layout.stale; return }
        onNote(draft)
    }

    private func navigate(_ action: Exit) {
        if case .move(let date, let target, let task) = action, date == start {
            if let task { choice = .showing(task) }
            tab = target
            return
        }
        if dirty { pending = action } else { proceed(action) }
    }

    private func proceed(_ action: Exit) {
        switch action {
        case .close: dismiss()
        case .move(let date, let target, let task):
            guard (try? WeekPolicy.validate(date)) != nil else { return }
            schedule = WeekScheduleDraft()
            choice = task.map(WeekFollowSelection.showing) ?? WeekFollowSelection()
            category = .all
            receipt = nil
            taskNotice = nil
            refreshID = UUID()
            notes = store.weeks.first(where: { $0.start == date })?.notes ?? WeekNotes()
            start = date
            tab = target
            notice = nil
            problem = nil
        }
    }

    private func reload() {
        do {
            notes = try store.reloadWeek(start: start, notes: notes, draft: schedule, version: version,
                                         omniEnabled: model.omniEnabled)
            version = store.generation
            refreshID = UUID()
            receipt = nil
            taskNotice = nil
            problem = nil
            notice = Layout.loaded
        } catch {
            notice = nil
            reloadIssue = error.localizedDescription
        }
    }

    private func save() {
        do {
            try store.saveWeek(start: start, notes: notes, version: version)
            version = store.generation
            notice = Layout.saved
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    private func remove() {
        do {
            try store.deleteWeek(start: start, version: version)
            notes = WeekNotes()
            version = store.generation
            notice = Layout.deleted
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    private func prepare(_ input: Request) async {
        guard !stale else { return }
        let previous = WeekPolicy.shift(input.start, by: WeekPolicy.prior)
        let current = saved, prior = store.weeks.first { $0.start == previous }
        let job = Task.detached(priority: .userInitiated) { [items = store.items] in
            let now = Date()
            let week = try current ?? WeekSnapshot.capture(items: items, start: input.start, at: now)
            let last = try previous.map { date in
                try prior ?? WeekSnapshot.capture(items: items, start: date, at: now)
            }
            return Comparison(week: week, previous: last, previousSaved: prior != nil)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, request == input, !stale else { return }
            comparison = next
            rendered = input
        } catch is CancellationError {} catch {
            guard request == input, !Task.isCancelled else { return }
            comparison = nil
            rendered = input
            problem = error.localizedDescription
            Desktop.log.error("Week overview unavailable")
        }
    }
}
