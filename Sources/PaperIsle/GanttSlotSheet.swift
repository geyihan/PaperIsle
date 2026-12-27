import SwiftUI
import IsleCore
import OSLog

/// A suggestion is tied to the listing which supplied the authorized busy spans.
/// Revoking a scope or replacing the lag archive discards the whole preview.
struct GanttSlotSheet: View {
    static let stale = "计划、范围或日历已变化，关闭后重新查找"
    private enum Layout {
        static let width: CGFloat = 520
        static let height: CGFloat = 452
        static let minList: CGFloat = 104
    }
    private struct Search: Equatable {
        let source: UUID?
        let term: String
    }
    private struct Selection: Equatable {
        let search: Search
        let item: UUID?
        let date: Date
    }

    private struct Proposal: Identifiable {
        let id = UUID()
        let request: Selection
        let row: GanttSlotChoices.Candidate
        let slot: DateInterval
    }
    @UIState private var draft: Proposal?
    @UIState private var pending: Proposal?
    @ObservedObject var store: PlanStore
    let input: GanttDependencyChoices.Input
    let projects: Set<String>
    let range: DateInterval
    let feed: CalendarBusyFeed.Result
    let enabled: Bool
    let readable: Bool
    let zone: TimeZone
    let isCurrent: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @UIState private var page: GanttSlotChoices?
    @UIState private var issue: String?
    @UIState private var query = ""
    @UIState private var results: [GanttSlotChoices.Candidate] = []
    @UIState private var completed: Search?
    @UIState private var selected: UUID?
    @UIState private var preview: Selection?
    @UIState private var slots: [DateInterval] = []
    @UIState private var clock = Date.now

    private var live: Bool {
        store.generation == input.version && zone == .current && enabled == CalendarBusyFeed.enabled &&
            (!enabled || (readable && CalendarBusyFeed.readable)) && isCurrent()
    }
    private var search: Search { Search(source: page?.id, term: query) }
    private var selection: Selection {
        Selection(search: search, item: completed == search ? selected : nil, date: clock)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text("查找任务空档").font(.title2.bold())
            if let issue {
                Text(issue)
            } else if !live {
                Text(Self.stale)
            } else if let page {
                panel(page)
            } else {
                ProgressView("正在核对计划与可用时段…")
            }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if pending != nil { ProgressView().controlSize(.small) }
                Text(pending == nil ? "仅确认后安排选中的本机任务，不移动其他任务。" : "正在重新核对空档…")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .disabled(pending != nil)
        .interactiveDismissDisabled(pending != nil)
        .confirmationDialog("确认本机排期", isPresented: Binding(
            get: { draft != nil }, set: { if !$0 { draft = nil } }
        ), titleVisibility: .visible, presenting: draft) { proposal in
            Button("确认排期") { pending = proposal }
            Button("取消", role: .cancel) { draft = nil }
        } message: { proposal in
            Text(verbatim: proposal.row.task.title + "\n未排期 → " + Self.label(proposal.slot))
        }
        .padding(PlannerLayout.margin)
        .frame(width: Layout.width, height: Layout.height, alignment: .topLeading)
        .task { await load() }
        .task {
            do { try await store.monitorRevision(input.version) }
            catch { if !Task.isCancelled { invalidate(Self.stale) } }
        }
        .task(id: pending?.id) { if let pending { await save(pending) } }
        .task(id: search) { await filter(search) }
        .task(id: selection) { await suggest(selection) }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(ActionRules.Limits.tick)) } catch { return }
                if draft == nil && pending == nil { clock = .now }
                guard live else { invalidate(Self.stale); return }
            }
        }
    }

    @ViewBuilder private func panel(_ page: GanttSlotChoices) -> some View {
        let plan = page.plan
        Text("图表范围内最多 \(GanttSlotPlan.horizon) 天 · 跳过周末 · \(plan.usedCalendar ? "已避开日历忙碌时段" : "未计入系统日历")")
            .font(.callout).foregroundStyle(.secondary)
        if plan.hasFloatingWork || plan.hasDefaultBlocks {
            Text([plan.hasFloatingWork ? "未定时的工作只计入每日容量" : nil,
                  plan.hasDefaultBlocks ? "缺估时的任务按默认时长计算" : nil]
                .compactMap { $0 }.joined(separator: "。")).font(.caption).foregroundStyle(.secondary)
        }
        if page.candidates.isEmpty {
            Text("没有符合条件的任务。请核对估时、项目筛选和前置任务。")
        } else {
            TextField("搜索任务或项目", text: $query).textFieldStyle(.roundedBorder)
            if (try? PlanPolicy.checkInput(query, "搜索", limit: PlanPolicy.maxTitle)) == nil {
                Text("搜索内容过长或包含换行。")
            } else if completed != search {
                ProgressView().controlSize(.small)
            } else if results.isEmpty {
                Text("没有匹配的任务。")
            } else {
                List(results, selection: $selected) { row in
                    HStack {
                        Text(row.task.title).lineLimit(1).help(row.task.title)
                        Spacer()
                        if let project = row.task.project { Text(project.fullName).lineLimit(1).foregroundStyle(.secondary) }
                        if let minutes = row.task.estimatedMinutes { Text("\(minutes) 分钟").monospacedDigit() }
                    }.tag(row.id)
                }
                .frame(minHeight: Layout.minList)
                .accessibilityLabel("未排期任务")
                if results.count == GanttDependencyChoices.pageSize {
                    Text("最多显示 \(GanttDependencyChoices.pageSize) 项，可继续搜索。").font(.caption)
                }
                if selected == nil {
                    Text("选择任务查看可用时段。")
                } else if preview == selection {
                    if slots.isEmpty {
                        Text("没有可用空档。请核对截止日、容量、依赖间隔或图表时段。")
                    } else {
                        ForEach(slots, id: \.start) { slot in
                            Button {
                                guard live, let row = results.first(where: { $0.id == selected }),
                                      preview == selection, slot.start >= Date.now else {
                                    invalidate(Self.stale)
                                    return
                                }
                                draft = Proposal(request: selection, row: row, slot: slot)
                            } label: {
                                Label(Self.label(slot), systemImage: "clock").monospacedDigit()
                            }.accessibilityHint("核对并确认本机排期")
                        }
                    }
                }
            }
        }
    }

    private func invalidate(_ message: String) {
        draft = nil
        pending = nil
        issue = message
        page = nil
        completed = nil
        selected = nil
        results = []
        slots = []
        preview = nil
    }

    private func load() async {
        guard live else { invalidate(Self.stale); return }
        guard !enabled || feed.status == .ready else {
            invalidate(feed.status.warning ?? Self.stale)
            return
        }
        let home = store.reportHome, items = store.items, catalog = input.enabled ? store.catalog : nil
        let preferences = store.preferences, dependencies = store.dependencies
        let archive = GanttLagArchive(home: home)
        let work = Task.detached(priority: .userInitiated) { [input, projects, range, feed, enabled, readable] in
            try GanttSlotChoices(input: input, projects: projects, range: range, now: .now, feed: feed,
                enabled: enabled, readable: readable, items: items, catalog: catalog,
                preferences: preferences, dependencies: dependencies, archive: archive)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
            guard !Task.isCancelled, live, issue == nil else { return }
            page = next
            PlanArchivePolicy.log.debug("Gantt slot search ready, candidates=\(next.candidates.count)")
            try await LocalArchiveFile<GanttLagPolicy>.monitor(home: home, allowMissing: !next.lags.hasFile) {
                try archive.check(next.lags)
            }
        } catch {
            guard !Task.isCancelled else { return }
            PlanArchivePolicy.log.warning("Gantt slot snapshot unavailable or stale")
            invalidate(page == nil ? "无法核对计划、依赖或日历时段，请重新查找。" : Self.stale)
        }
    }

    private static func label(_ slot: DateInterval) -> String {
        slot.start.formatted(date: .abbreviated, time: .shortened) + PlannerLayout.rangeSeparator +
            slot.end.formatted(date: .omitted, time: .shortened)
    }

    private func save(_ proposal: Proposal) async {
        guard let page, live, proposal.request == selection, preview == selection,
              slots.contains(proposal.slot), proposal.id == pending?.id else { invalidate(Self.stale); return }
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = input.enabled ? store.catalog : nil, archive = GanttLagArchive(home: store.reportHome)
        let worker = Task.detached(priority: .userInitiated) { [input, projects, range, enabled, readable] in
            try Task.checkCancellation()
            try archive.check(page.lags)
            let nextFeed = enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
            let now = Date.now
            let fresh = try GanttSlotChoices(input: input, projects: projects, range: range, now: now,
                feed: nextFeed, enabled: enabled, readable: readable, items: items, catalog: catalog,
                preferences: preferences, dependencies: dependencies, archive: archive)
            try archive.check(fresh.lags)
            return try GanttSlotApproval(proposal.row, slot: proposal.slot, asOf: proposal.request.date,
                                         displayed: page, refreshed: fresh, now: now)
        }
        do {
            let change = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, pending?.id == proposal.id, live, page.id == self.page?.id,
                  selection == proposal.request else { throw PlanArchivePolicy.stale }
            let context = GanttSlotChoices.Scope(input: input, projects: projects, range: range,
                                                 zone: zone, usesCalendar: enabled)
            try change.save(store: store, current: context)
            PlanArchivePolicy.log.info("Gantt slot confirmed locally")
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            PlanArchivePolicy.log.warning("Gantt slot change declined")
            invalidate("空档、计划或存储状态已变化，未能确认排期。请关闭并重新查找。")
        }
    }

    private func filter(_ request: Search) async {
        guard let page, live, request == search else { return }
        selected = nil
        let worker = Task.detached(priority: .userInitiated) { try page.matching(request.term) }
        let rows = try? await withTaskCancellationHandler(operation: { try await worker.value },
                                                          onCancel: { worker.cancel() })
        guard !Task.isCancelled, request == search, live else { return }
        results = rows ?? []
        completed = request
        selected = results.first?.id
    }

    private func suggest(_ request: Selection) async {
        guard let page, live, request == selection, let row = results.first(where: { $0.id == request.item })
        else { return }
        let worker = Task.detached(priority: .userInitiated) { try page.slots(for: row, asOf: request.date) }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                            onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == selection, live else { return }
            slots = next
            preview = request
        } catch {
            guard !Task.isCancelled, request == selection else { return }
            invalidate(Self.stale)
        }
    }
}
