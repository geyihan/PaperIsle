import SwiftUI
import CoreTransferable
import IsleCore

enum WeekBacklogModel {
    enum Filter: String, CaseIterable, Identifiable, Sendable {
        case unscheduled = "未排期"
        case partial = "部分已排"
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

    struct Listing: Sendable {
        var items = [PlanItem]()
        var remainders = [UUID: PlanRemainder]()
        var nextChange: Date?
    }

    static func canAppend(_ item: PlanItem, remainder: PlanRemainder) -> Bool {
        guard item.isUnfinished, item.origin != .omniFocus, let parts = item.scheduleParts,
              !parts.isEmpty, parts.count < PlanSchedulePart.maximumCount, !remainder.active,
              remainder.gapMinutes != .zero else { return false }
        return item.remainingPartMinutes != .zero
    }

    static func items(in snapshot: [PlanItem], weekStart: Date, today: Date, filter: Filter,
                      query: String = "", catalog: OmniCatalog?, preferences: PlanPreferences,
                      planFilter: PlanFilter, dependencies: [PlanDependency] = [],
                      timeIndex: PlanTimeIndex? = nil, calendar: Calendar = PlanPolicy.calendar) throws -> [PlanItem] {
        try listing(in: snapshot, weekStart: weekStart, today: today, filter: filter, query: query,
                    catalog: catalog, preferences: preferences, planFilter: planFilter,
                    dependencies: dependencies, timeIndex: timeIndex, calendar: calendar).items
    }

    static func listing(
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
    ) throws -> Listing {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(today)
        try PlanPolicy.validateDate(weekStart)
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

        var result = Listing()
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

            if !term.isEmpty {
                let titleMatch = item.title.localizedCaseInsensitiveContains(term)
                let projectMatch = item.project?.fullName.localizedCaseInsensitiveContains(term) ?? false
                guard titleMatch || projectMatch else { continue }
            }
            let matchesBucket: Bool
            switch filter {
            case .unscheduled:
                matchesBucket = item.planned == nil
            case .partial:
                guard item.scheduleParts != nil, item.origin != .omniFocus else { continue }
                // Resolve foreign wall times only in their stored zone. A valid clock
                // there can fall in a DST gap here. Keep that row for inspection.
                if let first = item.scheduleParts?.first, !first.uses(calendar.timeZone) {
                    try item.validate()
                    result.items.append(item)
                    continue
                }
                let detail = try PlanRemainder(item: item, now: today, calendar: calendar)
                // Even a fully booked task can need attention when its final slot
                // passes. Refresh it independently of the execution-status clock.
                if let boundary = detail.firstBoundary, boundary < (result.nextChange ?? .distantFuture) {
                    result.nextChange = boundary
                }
                guard detail.gapMinutes != .zero else { continue }
                guard result.remainders.updateValue(detail, forKey: item.id) == nil
                else { throw PlanArchivePolicy.invalidSync }
                matchesBucket = true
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

            result.items.append(item)
        }

        result.items.sort { a, b in
            let leftDue = a.due ?? .distantFuture
            let rightDue = b.due ?? .distantFuture
            if leftDue != rightDue { return leftDue < rightDue }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return result
    }
}

struct WeekRemainderLabel: Equatable {
    enum Copy {
        static let actualPrefix = "实际投入 "
        static let futurePrefix = "未来已排 "
        static let gapPrefix = "待补时长 "
        static let noRecord = "未记录"
        static let unestimated = "未估时，预览时填写剩余分钟数"
        static let active = "当前分段尚未结束，结束后再核对"
    }

    let actual: String
    let future: String
    let gap: String
    let isUnestimated: Bool
    let activeNotice: String?

    init(actualSeconds: Int, futureMinutes: Int, gapMinutes: Int?, active: Bool) {
        actual = Copy.actualPrefix + (actualSeconds > .zero ? PlanWorkFormat.duration(actualSeconds) : Copy.noRecord)
        future = Copy.futurePrefix + PlanTimeModel.formatMinutes(max(.zero, futureMinutes))
        if let gapMinutes {
            gap = Copy.gapPrefix + PlanTimeModel.formatMinutes(max(.zero, gapMinutes))
            isUnestimated = false
        } else {
            gap = Copy.unestimated
            isUnestimated = true
        }
        activeNotice = active ? Copy.active : nil
    }

}

struct WeekBacklogRail: View {
    private typealias Layout = PlanCalendarLayout
    private enum FilterGrid {
        static let columns = 2
        static let layout = Array(repeating: GridItem(.flexible(), spacing: MistLayout.compact), count: columns)
    }
    private enum Batch {
        static let append = "智能补排"
        static let supplementHint = "只补排缺少的时长，原有时段和实际用时保持不变。"
        static let placementHint = "拖到空档预览补排，原有时段保持不变"
        static let estimate = "预计 "
        static let noRoom = "原有时段已排满估时，请改期未执行的分段或核对总估时。"
        static let exhausted = "分段数量已达上限，请先调整现有时段。"
        static let blocked = "请在详情中核对任务状态和上级限制。"
        static let start = "批量智能排期", cancel = "取消", check = "全选", clear = "清空"
        static let limit = "前 \(SmartBatchRequest.maximumCount) 项"
        static let hint = "仅选择当前列表的未分段、未固定任务，每批最多 \(SmartBatchRequest.maximumCount) 项。"
        static let pinned = "排期已固定", parts = "请在详情中单独调整分段"
        static let chosen = "checkmark.square.fill", unchecked = "square"
        static func preview(_ count: Int) -> String { "预览 \(count) 项" }
    }
    let presentBatch: ([PlanItem]) -> Void
    let items: [PlanItem]
    let remainders: [UUID: PlanRemainder]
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
        if filter == .partial { return gridDefaultMinutes == nil ? Batch.supplementHint : Batch.placementHint }
        return gridDefaultMinutes == nil ? WeekBacklogModel.listHint : WeekBacklogModel.gridHint
    }

    private var batchHint: String { filter == .partial ? Batch.supplementHint : Batch.hint }

    private func eligibleForBatch(_ item: PlanItem) -> Bool {
        guard filter == .partial else { return SmartBatchInput.movable(item) }
        guard let detail = remainders[item.id], dragAccess.canSchedule(item) else { return false }
        return WeekBacklogModel.canAppend(item, remainder: detail)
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

            LazyVGrid(columns: FilterGrid.layout, spacing: MistLayout.compact) {
                ForEach(WeekBacklogModel.Filter.allCases) { option in
                    let selected = filter == option
                    Button { filter = option } label: {
                        Text(option.rawValue)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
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
                Text(gridHint)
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
        .onChange(of: filter) { _, _ in resetBatch() }
        .onChange(of: picking ? items.compactMap { eligibleForBatch($0) ? $0.id : nil } : []) { _, eligible in
            selected.formIntersection(eligible)
        }
    }

    private var batchControls: some View {
        HStack(spacing: MistLayout.gap) {
            if picking {
                let eligible = items.lazy.filter(eligibleForBatch).prefix(SmartBatchRequest.maximumCount + 1)
                let select = eligible.count > SmartBatchRequest.maximumCount ? Batch.limit : Batch.check
                Button(selected.isEmpty ? select : Batch.clear) {
                    if selected.isEmpty {
                        selected = Set(eligible.prefix(SmartBatchRequest.maximumCount).map(\.id))
                    } else { selected.removeAll() }
                }.disabled(eligible.isEmpty)
                Spacer(minLength: .zero)
                Button(Batch.cancel, action: resetBatch)
                Button(Batch.preview(selected.count)) {
                    let rows = items.filter { selected.contains($0.id) && eligibleForBatch($0) }
                    guard !rows.isEmpty, rows.count == selected.count else { return }
                    presentBatch(rows)
                }.disabled(selected.isEmpty)
            } else {
                Button(filter == .partial ? Batch.append : Batch.start) { picking = true }
                    .disabled(!items.contains(where: eligibleForBatch))
                Spacer(minLength: .zero)
            }
        }
        .controlSize(.small).help(batchHint)
    }

    private func resetBatch() {
        picking = false
        selected.removeAll()
    }

    private func remainderSummary(_ remainder: PlanRemainder) -> some View {
        let label = WeekRemainderLabel(
            actualSeconds: remainder.actualSeconds,
            futureMinutes: remainder.futureMinutes,
            gapMinutes: remainder.gapMinutes,
            active: remainder.active
        )
        return VStack(alignment: .leading, spacing: MistLayout.compact) {
            ViewThatFits(in: .horizontal) {
                Text(label.actual + Layout.separator + label.future)
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(label.actual)
                    Text(label.future)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Ink.secondary)
            if let notice = label.activeNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Ink.secondary)
            } else {
                Text(label.gap)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(label.isUnestimated ? Layout.amber : Ink.accent)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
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
        let remainder = filter == .partial ? remainders[item.id] : nil
        let chosen = selected.contains(item.id)
        let movable = eligibleForBatch(item)
        let appendable = gridDefaultMinutes != nil && movable && remainder?.gapMinutes != nil
        let draggable = !picking && (appendable || (item.scheduleParts == nil && dragAccess.canSchedule(item)))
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
                if let remainder {
                    remainderSummary(remainder)
                } else if filter == .partial {
                    Text(SmartBatchInput.Note.otherZone).font(.caption).foregroundStyle(Layout.amber)
                }
                if let remainder, !movable, !remainder.active {
                    let full = item.scheduleParts?.count == PlanSchedulePart.maximumCount
                    Text(full ? Batch.exhausted : (item.remainingPartMinutes == .zero ? Batch.noRoom : Batch.blocked))
                        .font(.caption).foregroundStyle(Layout.amber)
                } else if picking && !movable && filter != .partial {
                    Text(item.hasSchedulePin ? Batch.pinned : Batch.parts)
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                HStack(spacing: MistLayout.gap) {
                    if let duration = filter == .partial ? minutes : (minutes ?? gridDefaultMinutes) {
                        let prefix = filter == .partial ? Batch.estimate : (minutes == nil ? WeekBacklogModel.defaultDuration : "")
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
        .help(picking ? batchHint : (draggable ? gridHint + Layout.separator + WeekBacklogModel.detailHint : WeekBacklogModel.detailHint))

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
