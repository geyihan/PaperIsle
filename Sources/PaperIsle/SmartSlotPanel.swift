import SwiftUI
import IsleCore
import OSLog

/// Both previews and confirmations use a fresh full-range calendar query, even
/// when the selected day is outside the calendar page currently on screen.
struct SmartSlotPanel: View {
    private enum Layout {
        static let width: CGFloat = 520
        static let height: CGFloat = 492
        static let rowHeight: CGFloat = 28
        static let radius: CGFloat = 8
        static let highlight = 0.10
        static let titleLines = 1
        static let title = "智能排期", weekends = "包含周末"
        static let refresh = "刷新", refreshSymbol = "arrow.clockwise", refreshHelp = "重新查找空档"
        static let loading = "正在查找可用时段…", checking = "重新核对中…"
        static let confirm = "确认排期", local = "只调整当前任务", remote = "下一步确认 OmniFocus 写入方式"
        static let customWindow = "按每周可用时段"
        static let mode = "安排方式", period = "偏好时段", minimum = "每段至少"
        static let more = "排期偏好", automatic = "自动"
        static let remember = "在此 Mac 记住本项目偏好"
        static let memoryHelp = "立即保存当前工作范围内的项目偏好。包含周末仅本次有效。"
        static let continuous = "连续", earliest = "最早完成", balanced = "均衡安排", preferred = "偏好时段"
        static let updated = "日历有变化，确认时会重新核对所选时段。"
        static let changed = "所选时段已不可用，已重新查找，请重新选择。"
        static let split = "分段安排", replace = "替换原排期，实际用时不变", oneTask = "各段属于同一任务"
        static let selected = "checkmark.circle.fill", idle = "circle"
        static let calendar = "已避开所选日历的忙碌时段", calendarOff = "未计入 Apple 日历"
        static let missingOmni = "未读取 OmniFocus 任务", floating = "未定时任务仅占每日容量"
        static let retained = "可选保留 OmniFocus 原估时，按较长时长预留"
        static let defaultTime = "默认 ", reservedTime = "整项安排 "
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

    private struct Preview: Sendable {
        let plan: SmartSlotPlan
        let configuration: CalendarBusyFeed.Settings
        let remainder: PlanRemainder
    }

    private enum Choice: Equatable {
        case single(DateInterval)
        case split(SmartSlotPlan.Split)
    }

    @ObservedObject var store: PlanStore
    let request: SmartSlotRequest
    let omniEnabled: Bool
    let isCurrent: () -> Bool
    let cancel: () -> Void
    let commit: (DayTimelineTimeProposal) -> Void
    let commitParts: (PlanItem, GanttLagArchive.Snapshot) -> Void
    @UIState private var includeWeekends = false
    @UIState private var options = SmartSlotOptions()
    @UIState private var preference: SmartSlotPreference?
    @UIState private var remembered = false
    @UIState private var initialized: UUID?
    @UIState private var notice: String?
    @UIState private var preview: Preview?
    @UIState private var issue: String?
    @UIState private var selection: Choice?
    @UIState private var refresh = UUID()
    @UIState private var calendarRevision = UUID()
    @UIState private var confirming = false

    private var live: Bool {
        store.issue == nil && store.generation == request.version && request.zone == .current && isCurrent()
    }

    private var canSplit: Bool {
        request.item.origin != .omniFocus && request.item.localRepeat == nil &&
            (request.minutes ?? request.item.estimatedMinutes) != nil
    }

    private var effectiveOptions: SmartSlotOptions {
        canSplit ? options : SmartSlotOptions(mode: .continuous, period: options.period)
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
            } else {
                preferences
                if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
                if let issue {
                    Label(issue, systemImage: CalendarBusyFeed.warningIcon).foregroundStyle(.secondary)
                } else if let preview {
                    PlanRemainderSummary(remainder: preview.remainder)
                    results(preview.plan)
                } else {
                    ProgressView(Layout.loading).controlSize(.small)
                }
            }
            Spacer(minLength: .zero)
            Divider()
            HStack {
                if confirming {
                    ProgressView().controlSize(.small)
                    Text(Layout.checking)
                } else if case .split = selection {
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
        .frame(width: Layout.width, height: Layout.height, alignment: .topLeading)
        .disabled(confirming)
        .interactiveDismissDisabled(confirming)
        .onReceive(CalendarBusyFeed.changes) { _ in
            calendarRevision = UUID()
            // A background calendar update must not select a different slot
            // behind the user's back. Confirm always re-queries availability.
            if !confirming && live {
                if selection == nil { reload() } else { notice = Layout.updated }
            }
        }
        .task(id: [request.id, refresh]) { await load() }
        .task(id: confirming) { if confirming { await confirm() } }
    }

    @ViewBuilder private var preferences: some View {
        if canSplit {
            Picker(Layout.mode, selection: optionBinding(\.mode)) {
                ForEach(SmartSlotOptions.Mode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        }
        DisclosureGroup(Layout.more) {
            HStack {
                Picker(Layout.period, selection: optionBinding(\.period)) {
                    ForEach(SmartSlotOptions.Period.allCases, id: \.self) { period in
                        Text(period.label).tag(period)
                    }
                }
                if canSplit && options.mode != .continuous {
                    Picker(Layout.minimum, selection: optionBinding(\.minimumMinutes)) {
                        Text(Layout.automatic).tag(Int?.none)
                        ForEach(PlanCapacitySettings.blockChoices, id: \.self) { minutes in
                            Text(PlanTimeModel.formatMinutes(minutes)).tag(Optional(minutes))
                        }
                    }
                }
            }
            if let preference {
                Toggle(Layout.remember, isOn: Binding(get: { remembered }, set: { enabled in
                    guard live else { return }
                    remembered = enabled
                    preference.save(enabled ? options : nil)
                }))
                .toggleStyle(.checkbox).help(Layout.memoryHelp)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func optionBinding<T: Equatable>(_ path: WritableKeyPath<SmartSlotOptions, T>) -> Binding<T> {
        Binding(get: { options[keyPath: path] }, set: { value in
            guard live, value != options[keyPath: path] else { return }
            options[keyPath: path] = value
            if remembered { preference?.save(options) }
            reload()
        })
    }

    @ViewBuilder private func results(_ plan: SmartSlotPlan) -> some View {
        let capacity = store.preferences.effectiveCapacity
        let window = capacity.availabilityWindows?.isEmpty == false ? Layout.customWindow :
            capacity.workdayStart.label + PlannerLayout.rangeSeparator + capacity.workdayEnd.label
        let duration = (plan.usedDefault ? Layout.defaultTime : Layout.reservedTime) + PlanTimeModel.formatMinutes(plan.minutes)
        let range = plan.range.start.formatted(.dateTime.month().day()) + " 起 \(GanttSlotPlan.horizon) 天"
        Text(verbatim: [range, window, duration].joined(separator: Layout.separator))
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        if plan.slots.isEmpty && plan.split?.canCommit != true && plan.balanced == nil {
            Text(verbatim: plan.explanation ?? Layout.empty).foregroundStyle(.secondary)
            if let split = plan.split, !split.canCommit, !split.slots.isEmpty {
                Text(verbatim: Layout.shortfall(split, minutes: plan.minutes)).foregroundStyle(.secondary)
            }
        } else {
            ScrollView {
                VStack(spacing: .zero) {
                    if let first = plan.slots.first {
                        singleOption(first, plan: plan)
                    }
                    ForEach(plan.splitChoices, id: \.slots) { split in
                        option(.split(split), slots: split.slots,
                               label: split == plan.balanced ? Layout.balanced : Layout.split)
                    }
                    ForEach(plan.slots.dropFirst(), id: \.start) { slot in
                        singleOption(slot, plan: plan)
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

    private func singleOption(_ slot: DateInterval, plan: SmartSlotPlan) -> some View {
        let earliest = plan.slots.allSatisfy { slot.end <= $0.end } &&
            [plan.split, plan.balanced].allSatisfy { candidate in
                guard let candidate, candidate.canCommit, let last = candidate.slots.last else { return true }
                return slot.end <= last.end
            }
        let label = plan.options.period.contains(slot) ? Layout.preferred : (earliest ? Layout.earliest : Layout.continuous)
        return option(.single(slot), slots: [slot], label: label)
    }

    private func option(_ choice: Choice, slots: [DateInterval], label: String) -> some View {
        let selected = selection == choice
        return Button {
            selection = choice
        } label: {
            HStack(alignment: .top, spacing: PlannerLayout.gap) {
                Image(systemName: selected ? Layout.selected : Layout.idle)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(height: Layout.rowHeight)
                VStack(alignment: .leading, spacing: .zero) {
                    if case .split = choice {
                        Text("\(label) · \(slots.count) 段").font(.headline)
                            .frame(height: Layout.rowHeight)
                        ForEach(slots, id: \.start) { slot in timeRow(slot) }
                    } else if let first = slots.first {
                        HStack {
                            Text(label).font(.callout).foregroundStyle(.secondary)
                            timeRow(first)
                        }
                    }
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
        notice = nil
        refresh = UUID()
    }

    private func load() async {
        guard live else { return }
        if initialized != request.id {
            preview = nil
            selection = nil
            notice = nil
            issue = nil
            includeWeekends = false
            let memory = SmartSlotPreference(project: request.item.project, home: store.reportHome,
                                             work: store.preferences.workScope)
            let saved = memory?.read()
            preference = memory
            remembered = saved != nil
            options = saved ?? SmartSlotOptions()
            initialized = request.id
        }
        do {
            let next = try await search()
            try Task.checkCancellation()
            guard live else { throw PlanArchivePolicy.stale }
            preview = next
            selection = next.plan.slots.first.map(Choice.single)
            if selection == nil, let split = next.plan.splitChoices.first { selection = .split(split) }
            let partCount = next.plan.splitChoices.first?.slots.count ?? .zero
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
        let selectedOptions = effectiveOptions
        let generation = refresh
        let worker = Task.detached(priority: .userInitiated) { [request, includeWeekends] in
            try Task.checkCancellation()
            try check()
            if let prior { try archive.check(prior) }
            let now = Date.now
            let range = try request.range(now: now)
            let feed = configuration.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
            let next = try SmartSlotPlan(request: request, now: now, feed: feed, enabled: configuration.enabled,
                readable: configuration.enabled && CalendarBusyFeed.readable, items: items, catalog: catalog,
                preferences: preferences, dependencies: dependencies, archive: archive, includeWeekends: includeWeekends,
                options: selectedOptions)
            try Task.checkCancellation()
            try archive.check(next.lags)
            try check()
            let remainder = try PlanRemainder(item: request.item, now: now, catalog: catalog,
                                              settings: preferences.effectiveCapacity)
            return Preview(plan: next, configuration: configuration, remainder: remainder)
        }
        let next = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                         onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard live, revision == calendarRevision, generation == refresh, selectedOptions == effectiveOptions,
              configuration == CalendarBusyFeed.settings(),
              !configuration.enabled || CalendarBusyFeed.readable else { throw Problem(Layout.stale) }
        return next
    }

    private func confirm() async {
        defer { confirming = false }
        do {
            guard let preview, let selection, live else { throw Problem(Layout.stale) }
            let fresh = try await search(checking: preview)
            try Task.checkCancellation()
            guard live, confirming, selection == self.selection else { throw Problem(Layout.stale) }
            do {
                switch selection {
                case .single(let slot):
                    let proposal = try preview.plan.proposal(for: slot, refreshed: fresh.plan, now: .now)
                    PlanArchivePolicy.log.info("Smart schedule rechecked, forwarding time proposal")
                    commit(proposal)
                case .split(let split):
                    let updated = try preview.plan.splitProposal(for: split, refreshed: fresh.plan, now: .now)
                    PlanArchivePolicy.log.info("Smart schedule rechecked, forwarding all parts together")
                    commitParts(updated, fresh.plan.lags)
                }
            } catch {
                self.preview = fresh
                self.selection = nil
                notice = Layout.changed
                PlanArchivePolicy.log.notice("Smart schedule original slot unavailable, showing new choices")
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
