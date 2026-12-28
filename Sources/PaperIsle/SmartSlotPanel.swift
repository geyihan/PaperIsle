import SwiftUI
import IsleCore
import OSLog

/// Both previews and confirmations use a fresh full-range calendar query, even
/// when the selected day is outside the calendar page currently on screen.
struct SmartSlotPanel: View {
    private enum Layout {
        static let width: CGFloat = 472
        static let height: CGFloat = 372
        static let splitHeight: CGFloat = 460
        static let rowHeight: CGFloat = 36
        static let radius: CGFloat = 8
        static let highlight = 0.10
        static let titleLines = 1
        static let title = "智能排期", weekends = "包含周末"
        static let refresh = "刷新", refreshSymbol = "arrow.clockwise", refreshHelp = "重新查找空档"
        static let loading = "正在查找可用时段…", checking = "重新核对中…"
        static let confirm = "确认排期", local = "只调整当前任务", remote = "下一步确认 OmniFocus 写入方式"
        static let customWindow = "按每周可用时段"
        static let split = "分段安排", replace = "替换原排期，实际用时不变", oneTask = "各段属于同一任务"
        static let selected = "checkmark.circle.fill", idle = "circle"
        static let calendar = "已避开所选日历的忙碌时段", calendarOff = "未计入 Apple 日历"
        static let missingOmni = "未读取 OmniFocus 任务", floating = "未定时任务仅占每日容量"
        static let retained = "可选保留 OmniFocus 原估时，按较长时长预留"
        static let defaultTime = "默认 ", reservedTime = "预留 "
        static let stale = "计划或日历状态已变化，请重新查找空档。"
        static let empty = "没有能放下完整时长的空档。请核对截止日、可用时段和每日容量。"
        static let unavailable = "无法核对当前计划、依赖或日历，未执行排期。"
        static let separator = " · "

        static func shortfall(_ split: SmartSlotPlan.Split, minutes: Int) -> String {
            let available = PlanTimeModel.formatMinutes(minutes - split.remainingMinutes)
            let remaining = PlanTimeModel.formatMinutes(split.remainingMinutes)
            return "截止或搜索范围内可排 \(available)，还差 \(remaining)。未排入任何时段。"
        }
    }

    private struct Preview {
        let plan: SmartSlotPlan
        let configuration: CalendarBusyFeed.Settings
    }

    private enum Choice: Equatable {
        case single(DateInterval)
        case split
    }

    @ObservedObject var store: PlanStore
    let request: SmartSlotRequest
    let omniEnabled: Bool
    let isCurrent: () -> Bool
    let cancel: () -> Void
    let commit: (DayTimelineTimeProposal) -> Void
    let commitParts: (PlanItem, GanttLagArchive.Snapshot) -> Void
    @UIState private var includeWeekends = false
    @UIState private var preview: Preview?
    @UIState private var issue: String?
    @UIState private var selection: Choice?
    @UIState private var refresh = UUID()
    @UIState private var calendarRevision = UUID()
    @UIState private var confirming = false

    private var live: Bool {
        store.issue == nil && store.generation == request.version && request.zone == .current && isCurrent()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(Layout.title).font(.title2.bold())
                Spacer()
                Toggle(Layout.weekends, isOn: $includeWeekends).toggleStyle(.checkbox)
                    .onChange(of: includeWeekends) { _, _ in reload() }
                Button(Layout.refresh, systemImage: Layout.refreshSymbol, action: reload)
                    .labelStyle(.iconOnly).help(Layout.refreshHelp)
            }
            Text(verbatim: request.item.title).font(.headline).lineLimit(Layout.titleLines)
            if !live {
                Text(Layout.stale)
            } else if let issue {
                Label(issue, systemImage: CalendarBusyFeed.warningIcon).foregroundStyle(.secondary)
            } else if let preview {
                results(preview.plan)
            } else {
                ProgressView(Layout.loading).controlSize(.small)
            }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if confirming {
                    ProgressView().controlSize(.small)
                    Text(Layout.checking)
                } else if selection == .split {
                    Text(request.item.planned == nil ? Layout.oneTask : Layout.replace)
                } else {
                    Text(request.item.origin == .omniFocus ? Layout.remote : Layout.local)
                }
                Spacer()
                Button(PlannerLayout.cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(Layout.confirm) { confirming = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!live || selection == nil || preview == nil)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Layout.width, height: preview?.plan.split?.canCommit == true ? Layout.splitHeight : Layout.height,
               alignment: .topLeading)
        .disabled(confirming)
        .interactiveDismissDisabled(confirming)
        .onReceive(CalendarBusyFeed.changes) { _ in
            calendarRevision = UUID()
            if !confirming && live { reload() }
        }
        .task(id: refresh) { await load() }
        .task(id: confirming) { if confirming { await confirm() } }
    }

    @ViewBuilder private func results(_ plan: SmartSlotPlan) -> some View {
        let capacity = store.preferences.effectiveCapacity
        let window = capacity.availabilityWindows?.isEmpty == false ? Layout.customWindow :
            capacity.workdayStart.label + PlannerLayout.rangeSeparator + capacity.workdayEnd.label
        let duration = (plan.usedDefault ? Layout.defaultTime : Layout.reservedTime) + PlanTimeModel.formatMinutes(plan.minutes)
        let range = plan.range.start.formatted(.dateTime.month().day()) + " 起 \(GanttSlotPlan.horizon) 天"
        Text(verbatim: [range, window, duration].joined(separator: Layout.separator))
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        if let split = plan.split, !split.canCommit {
            Text(verbatim: Layout.shortfall(split, minutes: plan.minutes)).foregroundStyle(.secondary)
        } else if plan.slots.isEmpty && plan.split == nil {
            Text(Layout.empty).foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(spacing: .zero) {
                    ForEach(plan.slots, id: \.start) { slot in
                        option(.single(slot), slots: [slot])
                    }
                    if let split = plan.split, split.canCommit {
                        option(.split, slots: split.slots)
                    }
                }
            }
        }
        let coverage = plan.usedCalendar ? Layout.calendar : Layout.calendarOff
        Text(verbatim: notes(for: plan, coverage: coverage, capacity: capacity))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func notes(for plan: SmartSlotPlan, coverage: String, capacity: PlanCapacitySettings) -> String {
        var notes = [coverage]
        if omniEnabled && store.catalog == nil { notes.append(Layout.missingOmni) }
        if store.preferences.workScope.active { notes.append(PlannerLayout.Work.active) }
        if plan.hasFloatingWork { notes.append(Layout.floating) }
        if plan.hasDefaultBlocks { notes.append("其他未估时任务按 \(capacity.defaultBlockMinutes) 分钟计算") }
        if plan.minutes < DayTimelineLayout.minBlockMinutes {
            notes.append("时间网格最少保留 \(DayTimelineLayout.minBlockMinutes) 分钟")
        }
        if let desired = request.minutes, desired < plan.minutes {
            notes.append(Layout.retained)
        }
        return notes.joined(separator: Layout.separator)
    }

    private func timeRow(_ slot: DateInterval) -> some View {
        let date = slot.start.formatted(.dateTime.month().day().weekday())
        let hours = slot.start.formatted(date: .omitted, time: .shortened) + PlannerLayout.rangeSeparator +
            slot.end.formatted(date: .omitted, time: .shortened)
        return HStack {
            Text(verbatim: date)
            Spacer()
            Text(verbatim: hours).monospacedDigit()
        }
        .frame(height: Layout.rowHeight)
    }

    private func option(_ choice: Choice, slots: [DateInterval]) -> some View {
        let selected = selection == choice
        return Button {
            selection = choice
        } label: {
            HStack(alignment: .top, spacing: PlannerLayout.gap) {
                Image(systemName: selected ? Layout.selected : Layout.idle)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(height: Layout.rowHeight)
                VStack(alignment: .leading, spacing: .zero) {
                    if choice == .split {
                        Text("\(Layout.split) · \(slots.count) 段").font(.headline)
                            .frame(height: Layout.rowHeight)
                    }
                    ForEach(slots, id: \.start) { slot in timeRow(slot) }
                }
            }
            .padding(.horizontal, PlannerLayout.gap)
            .background(selected ? Color.accentColor.opacity(Layout.highlight) : .clear,
                        in: RoundedRectangle(cornerRadius: Layout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func reload() {
        preview = nil
        selection = nil
        issue = nil
        refresh = UUID()
    }

    private func load() async {
        guard live else { return }
        do {
            let next = try await search()
            try Task.checkCancellation()
            guard live else { throw PlanArchivePolicy.stale }
            preview = next
            selection = next.plan.slots.first.map(Choice.single)
            if selection == nil && next.plan.split?.canCommit == true { selection = .split }
            let partCount = next.plan.split?.slots.count ?? .zero
            PlanArchivePolicy.log.debug("Smart schedule preview ready, slots=\(next.plan.slots.count), parts=\(partCount)")
        } catch {
            guard !Task.isCancelled else { return }
            issue = (error as? Problem)?.message ?? Layout.unavailable
            PlanArchivePolicy.log.warning("Smart schedule preview unavailable")
        }
    }

    private func search(checking displayed: Preview? = nil) async throws -> Preview {
        let configuration = CalendarBusyFeed.settings()
        let revision = calendarRevision
        guard live, displayed?.configuration == nil || displayed?.configuration == configuration else {
            throw Problem(Layout.stale)
        }
        let items = store.items, catalog = omniEnabled ? store.catalog : nil
        let preferences = store.preferences, dependencies = store.dependencies
        let archive = GanttLagArchive(home: store.reportHome)
        let check = store.reviewRevisionCheck()
        let prior = displayed?.plan.lags
        let worker = Task.detached(priority: .userInitiated) { [request, includeWeekends] in
            try Task.checkCancellation()
            try check()
            if let prior { try archive.check(prior) }
            let now = Date.now
            let range = try request.range(now: now)
            let feed = configuration.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
            let next = try SmartSlotPlan(request: request, now: now, feed: feed, enabled: configuration.enabled,
                readable: configuration.enabled && CalendarBusyFeed.readable, items: items, catalog: catalog,
                preferences: preferences, dependencies: dependencies, archive: archive, includeWeekends: includeWeekends)
            try Task.checkCancellation()
            try archive.check(next.lags)
            try check()
            return next
        }
        let next = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                         onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard live, revision == calendarRevision, configuration == CalendarBusyFeed.settings(),
              !configuration.enabled || CalendarBusyFeed.readable else { throw Problem(Layout.stale) }
        return Preview(plan: next, configuration: configuration)
    }

    private func confirm() async {
        defer { confirming = false }
        do {
            guard let preview, let selection, live else { throw Problem(Layout.stale) }
            let fresh = try await search(checking: preview)
            try Task.checkCancellation()
            guard live, confirming, selection == self.selection else { throw Problem(Layout.stale) }
            switch selection {
            case .single(let slot):
                let proposal = try preview.plan.proposal(for: slot, refreshed: fresh.plan, now: .now)
                PlanArchivePolicy.log.info("Smart schedule rechecked, forwarding time proposal")
                commit(proposal)
            case .split:
                let updated = try preview.plan.splitProposal(refreshed: fresh.plan, now: .now)
                PlanArchivePolicy.log.info("Smart schedule rechecked, forwarding all parts together")
                commitParts(updated, fresh.plan.lags)
            }
        } catch {
            guard !Task.isCancelled else { return }
            issue = (error as? Problem)?.message ?? Layout.unavailable
            preview = nil
            selection = nil
            PlanArchivePolicy.log.warning("Smart schedule confirmation rejected")
        }
    }
}
