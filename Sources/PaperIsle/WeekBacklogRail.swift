import SwiftUI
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
        let projectStatuses = PlanTimeModel.projectStatusMap(catalog: catalog)
        let blockedByDep = PlanTimeModel.blockedSuccessors(dependencies: dependencies, items: snapshot)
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
                    matchesBucket = item.planned == nil || calendar.startOfDay(for: item.planned!) < todayStart
                } else {
                    matchesBucket = false
                }
            case .overdue:
                let pastPlan = item.planned.map { calendar.startOfDay(for: $0) < weekDayStart } ?? false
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
    let items: [PlanItem]
    @Binding var filter: WeekBacklogModel.Filter
    @Binding var query: String
    let today: Date
    let catalog: OmniCatalog?
    let dependencies: [PlanDependency]
    let allItems: [PlanItem]
    let dragAccess: GanttMove.Access
    let dragSession: UUID
    let storeGeneration: UUID
    let onDragStart: (PlanItem) -> Void
    let addUnscheduled: () -> Void
    let edit: (PlanItem) -> Void
    let close: () -> Void

    private var projectStatuses: [String: OmniCatalog.ProjectStatus] {
        PlanTimeModel.projectStatusMap(catalog: catalog)
    }
    private var blockedByDep: Set<UUID> {
        PlanTimeModel.blockedSuccessors(dependencies: dependencies, items: allItems)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Layout.frameRadius, style: .continuous)
        let statuses = projectStatuses
        let blocked = blockedByDep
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

            Divider()

            if items.isEmpty {
                BlankState(symbol: "tray", title: "暂无匹配任务", detail: "拖拽任务到左侧日期列即可排期。")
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
        let draggable = dragAccess.canSchedule(item)
        let card = Button { edit(item) } label: {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                HStack(alignment: .top, spacing: MistLayout.verticalInset) {
                    if draggable {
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
                HStack(spacing: MistLayout.gap) {
                    if let minutes {
                        Text(PlanTimeModel.formatMinutes(minutes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Ink.accent)
                    }
                    if let due = item.due {
                        Text(due.formatted(Desktop.dateFormat) + " 截止")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(due < today ? Layout.amber : Ink.secondary)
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
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
            }
            .opacity(availability.isAvailable ? 1.0 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(draggable ? "拖动到左侧日期列进行排期，或点击查看详情" : "点击查看详情")

        if draggable {
            card.draggable(PlanDragPayload(
                sessionID: dragSession,
                storeGeneration: storeGeneration,
                taskID: item.id,
                fromBacklog: true
            )) {
                onDragStart(item)
                return Text(verbatim: item.title)
                    .font(.callout)
                    .padding(.horizontal, MistLayout.interval)
                    .padding(.vertical, MistLayout.compact)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        } else {
            card
        }
    }
}
