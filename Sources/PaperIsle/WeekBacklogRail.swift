import SwiftUI
import CoreTransferable
import IsleCore

enum WeekBacklogModel {
    enum Filter: String, CaseIterable, Identifiable, Sendable {
        case unscheduled = "未排期"
        case dueSoon = "临近截止"
        case overdue = "已逾期/已过"
        var id: Self { self }
    }

    static let soonDays = PlanPolicy.weekDays
    static let railWidth: CGFloat = 250
    static let wideThreshold: CGFloat = 1_080
    static let gridHint = "拖到对应日期和时刻，按 \(DayTimelineLayout.snapMinutes) 分钟对齐"
    static let listHint = "拖动到左侧日期列进行排期"
    static let detailHint = "点击查看详情"
    static let defaultDuration = "默认 "

    static func items(
        in snapshot: [PlanItem],
        weekStart: Date,
        today: Date,
        filter: Filter,
        query: String = "",
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        planFilter: PlanFilter,
        dependencies: [PlanDependency] = [],
        timeIndex: PlanTimeIndex? = nil,
        calendar: Calendar = PlanPolicy.calendar
    ) throws -> [PlanItem] {
        try Task.checkCancellation()
        guard snapshot.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let selected = try planFilter.validatedSelection(preferences: preferences)
        let work = try preferences.workScope.resolve(catalog: catalog)
        let customer = try planFilter.customerResolution(in: catalog, work: work)
        var tagParents = [String: String]()
        if preferences.group == .tag, !selected.isEmpty, !preferences.collapsed.isEmpty {
            tagParents = try PlanTagTree.scoped(snapshot, catalog: catalog, customer: customer, work: work).parent
        }
        let schedules: OmniPlanSchedules
        if let catalog {
            schedules = try OmniPlanSchedules(validated: catalog, items: snapshot)
        } else {
            schedules = .init()
        }

        let todayStart = calendar.startOfDay(for: today)
        let weekDayStart = calendar.startOfDay(for: weekStart)
        let soonEnd = calendar.date(byAdding: .day, value: soonDays, to: todayStart) ?? todayStart
        let timeData = timeIndex ?? PlanTimeIndex(items: snapshot, catalog: catalog, dependencies: dependencies)
        let projectStatuses = timeData.statuses
        let blockedByDep = timeData.blocked
        let term = query.clean

        var rows = [PlanItem]()
        for item in snapshot {
            try Task.checkCancellation()
            guard !item.missing,
                  item.status == .todo || item.status == .doing,
                  work.includes(item),
                  customer?.includes(item) ?? true,
                  planFilter.source == nil || planFilter.source == item.origin,
                  PlanProjection.matchesGroup(item, preferences: preferences, selected: selected, tagParents: tagParents)
            else { continue }

            // Followers inherit their parent's schedule and never belong in the backlog rail.
            if item.planned == nil, schedules[item] != nil { continue }

            if planFilter.hideUnavailable {
                let avail = PlanTimeModel.availability(
                    for: item, referenceDay: todayStart, catalog: catalog,
                    projectStatuses: projectStatuses, blockedByDependency: blockedByDep,
                    calendar: calendar
                )
                guard avail.isAvailable else { continue }
            }

            let matchesBucket: Bool
            switch filter {
            case .unscheduled:
                matchesBucket = item.planned == nil
            case .dueSoon:
                if let due = item.due, due >= todayStart, due < soonEnd {
                    matchesBucket = item.lastScheduledDay.map { calendar.startOfDay(for: $0) < todayStart } ?? true
                } else {
                    matchesBucket = false
                }
            case .overdue:
                let pastPlan = item.lastScheduledDay.map { calendar.startOfDay(for: $0) < weekDayStart } ?? false
                let pastDue = item.due.map { $0 < todayStart } ?? false
                matchesBucket = pastPlan || pastDue
            }
            guard matchesBucket else { continue }

            if !term.isEmpty {
                let titleMatch = item.title.localizedCaseInsensitiveContains(term)
                let projectMatch = item.project?.fullName.localizedCaseInsensitiveContains(term) ?? false
                guard titleMatch || projectMatch else { continue }
            }
            rows.append(item)
        }

        rows.sort { a, b in
            let leftDue = a.due ?? .distantFuture
            let rightDue = b.due ?? .distantFuture
            if leftDue != rightDue { return leftDue < rightDue }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return rows
    }
}

struct WeekBacklogRail: View {
    private typealias Layout = PlanCalendarLayout
    private enum Batch {
        static let start = "批量智能排期", cancel = "取消", check = "全选", clear = "清空"
        static let limit = "前 \(SmartBatchRequest.maximumCount) 项"
        static let hint = "仅选择当前列表的未分段、未固定任务，每批最多 \(SmartBatchRequest.maximumCount) 项。"
        static let pinned = "排期已固定", parts = "请在详情中单独调整分段"
        static let chosen = "checkmark.square.fill", unchecked = "square"
        static func preview(_ count: Int) -> String { "预览 \(count) 项" }
    }
    let presentBatch: ([PlanItem]) -> Void
    let items: [PlanItem]
    @Binding var filter: WeekBacklogModel.Filter
    @Binding var query: String
    let today: Date
    let catalog: OmniCatalog?
    let timeIndex: PlanTimeIndex
    let dragAccess: GanttMove.Access
    let dragSession: UUID
    let storeGeneration: UUID
    let onDragStart: (PlanItem) -> Void
    let addUnscheduled: () -> Void
    let edit: (PlanItem) -> Void
    let close: () -> Void
    var gridDefaultMinutes: Int? = nil
    @UIState private var picking = false
    @UIState private var selected = Set<UUID>()

    private var gridHint: String {
        gridDefaultMinutes == nil ? WeekBacklogModel.listHint : WeekBacklogModel.gridHint
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Layout.frameRadius, style: .continuous)
        let statuses = timeIndex.statuses
        let blocked = timeIndex.blocked
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.gap) {
                Text("待排任务").font(.headline)
                Text("\(items.count)").font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                Spacer(minLength: .zero)
                IconButton("plus", "新建未排期任务", action: addUnscheduled)
                IconButton("xmark", "收起待排栏", action: close)
            }
            .padding(.horizontal, Layout.columnInset)
            .padding(.vertical, MistLayout.gap)

            HStack(spacing: MistLayout.compact) {
                ForEach(WeekBacklogModel.Filter.allCases) { option in
                    let selected = filter == option
                    Button { filter = option } label: {
                        Text(option.rawValue)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .padding(.horizontal, MistLayout.gap)
                            .padding(.vertical, MistLayout.compact)
                            .foregroundStyle(selected ? Ink.sheet : Ink.primary)
                            .background(selected ? Ink.accent : Ink.paper, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Layout.columnInset)
            .padding(.bottom, MistLayout.gap)

            PlanChoiceSearch(text: $query, prompt: "搜索待排任务")
                .padding(.horizontal, Layout.columnInset)
                .padding(.bottom, MistLayout.gap)

            if !items.isEmpty {
                batchControls
                    .padding(.horizontal, Layout.columnInset)
                    .padding(.bottom, MistLayout.gap)
            }

            if gridDefaultMinutes != nil && !items.isEmpty && !picking {
                Text(WeekBacklogModel.gridHint)
                    .font(.caption)
                    .foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Layout.columnInset)
                    .padding(.bottom, MistLayout.gap)
            }

            Divider()

            if items.isEmpty {
                BlankState(symbol: "tray", title: "暂无匹配任务", detail: gridHint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                        ForEach(items) { item in
                            backlogRow(item, projectStatuses: statuses, blockedByDep: blocked)
                        }
                    }
                    .padding(Layout.columnInset)
                }
            }
        }
        .frame(width: WeekBacklogModel.railWidth)
        .frame(maxHeight: .infinity)
        .background(Ink.sheet, in: shape)
        .overlay { shape.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        .onChange(of: storeGeneration) { _, _ in resetBatch() }
        .onChange(of: query) { _, _ in selected.removeAll() }
        .onChange(of: filter) { _, _ in selected.removeAll() }
        .onChange(of: picking ? items.map(\.id) : []) { _, visible in selected.formIntersection(visible) }
    }

    private var batchControls: some View {
        HStack(spacing: MistLayout.gap) {
            if picking {
                let eligible = items.lazy.filter(SmartBatchInput.movable).prefix(SmartBatchRequest.maximumCount + 1)
                let select = eligible.count > SmartBatchRequest.maximumCount ? Batch.limit : Batch.check
                Button(selected.isEmpty ? select : Batch.clear) {
                    if selected.isEmpty {
                        selected = Set(eligible.prefix(SmartBatchRequest.maximumCount).map(\.id))
                    } else { selected.removeAll() }
                }.disabled(eligible.isEmpty)
                Spacer(minLength: .zero)
                Button(Batch.cancel, action: resetBatch)
                Button(Batch.preview(selected.count)) {
                    let rows = items.filter { selected.contains($0.id) && SmartBatchInput.movable($0) }
                    guard !rows.isEmpty, rows.count == selected.count else { return }
                    presentBatch(rows)
                }.disabled(selected.isEmpty)
            } else {
                Button(Batch.start) { picking = true }
                    .disabled(!items.contains(where: SmartBatchInput.movable))
                Spacer(minLength: .zero)
            }
        }
        .controlSize(.small).help(Batch.hint)
    }

    private func resetBatch() {
        picking = false
        selected.removeAll()
    }

    @ViewBuilder
    private func backlogRow(
        _ item: PlanItem,
        projectStatuses: [String: OmniCatalog.ProjectStatus],
        blockedByDep: Set<UUID>
    ) -> some View {
        let availability = PlanTimeModel.availability(
            for: item, referenceDay: today, catalog: catalog,
            projectStatuses: projectStatuses, blockedByDependency: blockedByDep
        )
        let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
        let draggable = !picking && item.scheduleParts == nil && dragAccess.canSchedule(item)
        let chosen = selected.contains(item.id)
        let movable = SmartBatchInput.movable(item)
        let card = Button {
            if !picking { edit(item) }
            else if chosen { selected.remove(item.id) }
            else if movable, selected.count < SmartBatchRequest.maximumCount { selected.insert(item.id) }
        } label: {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                HStack(alignment: .top, spacing: MistLayout.verticalInset) {
                    if picking {
                        Image(systemName: chosen ? Batch.chosen : Batch.unchecked)
                            .foregroundStyle(chosen ? Ink.accent : Ink.secondary)
                    } else if draggable {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption2).foregroundStyle(Ink.secondary)
                            .padding(.top, 2)
                    }
                    Text(verbatim: item.title)
                        .font(.callout)
                        .foregroundStyle(Ink.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if picking && !movable {
                    Text(item.hasSchedulePin ? Batch.pinned : Batch.parts)
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                HStack(spacing: MistLayout.gap) {
                    if let duration = minutes ?? gridDefaultMinutes {
                        let prefix = minutes == nil ? WeekBacklogModel.defaultDuration : ""
                        Text(prefix + PlanTimeModel.formatMinutes(duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Ink.accent)
                    }
                    if let due = item.due {
                        Text(due.formatted(Desktop.dateFormat) + " 截止")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(PlanDeadline.hasPassed(item, at: today) ? Layout.amber : Ink.secondary)
                    }
                    if !availability.isAvailable, let badge = availability.badge() {
                        Label(badge, systemImage: availability.symbol ?? "hourglass")
                            .font(.caption2)
                            .foregroundStyle(Ink.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(MistLayout.gap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen ? Ink.selected : Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
            }
            .opacity(availability.isAvailable ? 1.0 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(picking && (!movable || (!chosen && selected.count >= SmartBatchRequest.maximumCount)))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(picking ? Batch.hint : (draggable ? gridHint + Layout.separator + WeekBacklogModel.detailHint : WeekBacklogModel.detailHint))

        if draggable {
            let payload = PlanDragPayload(
                sessionID: dragSession,
                storeGeneration: storeGeneration,
                taskID: item.id,
                fromBacklog: true
            )
            card.weekTaskDrag(payload, item: item, start: onDragStart)
        } else {
            card
        }
    }
}

extension View {
    /// A preview may be built repeatedly. Set drag state only when the provider is requested.
    func weekTaskDrag(_ payload: PlanDragPayload, item: PlanItem, start: @escaping (PlanItem) -> Void) -> some View {
        onDrag {
            let provider = NSItemProvider()
            provider.register(payload)
            start(item)
            return provider
        } preview: {
            Text(verbatim: item.title)
                .font(.callout)
                .lineLimit(PlanCalendarLayout.secondaryLines)
                .frame(maxWidth: WeekBacklogModel.railWidth, alignment: .leading)
                .padding(.horizontal, MistLayout.interval)
                .padding(.vertical, MistLayout.compact)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
    }
}
