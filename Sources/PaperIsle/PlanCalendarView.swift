import SwiftUI
import IsleCore

enum PlanCalendarLayout {
    static let daysPerWeek = PlanPolicy.weekDays
    static let weekPreview = 50
    enum Outline {
        static let compactIndent: CGFloat = 12, indent: CGFloat = 20
        static let compactLevels = 2, levels = 8
        static let expand = "chevron.right", collapse = "chevron.down"
        static let expandLabel = "展开", collapseLabel = "收起"
        static let unscheduled = PlanScope.unscheduled.rawValue
        static let contextHelp = "跟随最近有计划的上级任务，不增加当天的计划数。"
        static func children(_ count: Int) -> String { "子任务 \(count)" }
        static func all(_ count: Int) -> String { "查看全部 \(count) 项" }
    }
    static let titleLines = 3
    static let secondaryLines = 1
    static let projectLines = 2
    static let monthDayHeight: CGFloat = 62
    static let monthBarHeight: CGFloat = 30
    static let dayNumber: CGFloat = 23
    static let dayTitle: CGFloat = 13
    enum Plain {
        static let dayNumber: CGFloat = 25
        static let dayTitle: CGFloat = 14
        static let dayTint = 0.24
        static let tagTint = 0.68
        static let taskGap: CGFloat = 7
        static let rowGap: CGFloat = 16
        static let addSize: CGFloat = 22
        static let addIcon: CGFloat = 12
        static let newTask = "添加任务"
    }
    static let statusSize: CGFloat = 15
    static let timeSize: CGFloat = 11
    static let progressHeight: CGFloat = 4
    static let capacityHeight: CGFloat = 3
    static let agendaInset: CGFloat = 16
    static let columnInset: CGFloat = 10
    static let rowGap: CGFloat = 14
    static let taskGap: CGFloat = 5
    static let selectedTint = 0.38
    static let frameRadius: CGFloat = 12
    static let secondaryInset: CGFloat = 4
    static let highlightInset: CGFloat = 3
    static let created = "刚刚新建"
    static let weekDays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
    static let separator = " · "
    static let valueMissing = "—"
    static let add = "新建任务"
    static let details = "查看任务详情"
    static let running = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.61, green: 0.78, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.17, green: 0.36, blue: 0.58, alpha: 1)
    })
    static let amber = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.94, green: 0.74, blue: 0.44, alpha: 1)
            : NSColor(srgbRed: 0.54, green: 0.33, blue: 0.04, alpha: 1)
    })

    static func weekday(_ date: Date) -> String {
        let position = PlanPolicy.calendar.component(.weekday, from: date) - 1
        return weekDays.indices.contains(position) ? weekDays[position] : valueMissing
    }

    static func progress(finished: Int, total: Int) -> CGFloat {
        guard total > .zero, finished > .zero else { return .zero }
        return CGFloat(min(finished, total)) / CGFloat(total)
    }

    static func monthRows(_ days: [PlanDay]) -> [ArraySlice<PlanDay>] {
        stride(from: days.startIndex, to: days.endIndex, by: daysPerWeek).map {
            days[$0..<min(days.endIndex, $0 + daysPerWeek)]
        }
    }
}

/// The caller owns filtering, date assignment and writes. Calendar rows send
/// completion requests through the same callback across all time scopes.
struct PlanCalendarView: View {
    @Environment(\.paperStyle) private var paperStyle
    let scope: PlanScope
    let days: [PlanDay]
    let focus: Date
    let today: Date
    let group: PlanGroup
    var projectLabels = PlanProjectLabels()
    let selectDay: (Date) -> Void
    let add: (Date?) -> Void
    let edit: (PlanItem) -> Void
    let toggle: (PlanItem) -> Void
    let reveal: (PlanItem) -> Void
    var omniEnabled = false
    var completion: OmniCompletionAccess = .disabled
    var createdID: UUID? = nil
    var onlyUnfinished = false
    var hierarchy: PlannerListHierarchy = .empty
    var mixedCustomer = false
    var dayCapacities: [Date: DayCapacitySummary] = [:]
    var availabilities: [UUID: PlanAvailability] = [:]
    var runningIDs: Set<UUID> = []
    var executionPhases: [UUID: PlanExecution.Phase] = [:]
    var catalog: OmniCatalog? = nil
    var dragAccess: GanttMove.Access? = nil
    var dragSession = UUID()
    var storeGeneration = UUID()
    var activeDraggedItem: PlanItem? = nil
    var weeklyFocusIDs: Set<UUID> = []
    var onDragStart: ((PlanItem) -> Void)? = nil
    var onDropTask: ((PlanDragPayload, Date) -> Void)? = nil
    var onToggleWeeklyFocus: ((PlanItem) -> Void)? = nil
    var selectDayCapacity: ((Date) -> Void)? = nil
    var quickReschedule: ((PlanItem, Date?, String) -> Void)? = nil
    var changeProgress: ((PlanItem) -> Void)? = nil
    var onHideHighlight: (() -> Void)? = nil
    var narrowWeek = false
    @AppStorage(PlanCreationUI.showOriginsKey) private var showOrigins = false
    @UIState private var collapsed = Set<UUID>()
    @UIState private var hoveredDropDay: Date? = nil
    @Environment(\.inlineTask) private var inline
    private var locating: UUID? { inline?.entry.anchor ?? createdID }

    private typealias Layout = PlanCalendarLayout
    private typealias WeekStyle = WeekPlanStyle
    private var plain: Bool { paperStyle == .plain }
    private var weekly: Bool { scope == .week }
    @UIState private var hoveredHeader: Date?
    @FocusState private var capacityFocus: Date?
    @FocusState private var addFocus: Date?
    private var columnInset: CGFloat {
        guard weekly else { return Layout.columnInset }
        return narrowWeek ? WeekStyle.narrowDayInset : WeekStyle.dayInset
    }
    private var dayTint: Double { plain ? Layout.Plain.dayTint : Layout.selectedTint }
    private var calendar: Calendar { PlanPolicy.calendar }
    private func isToday(_ date: Date) -> Bool { calendar.isDate(date, inSameDayAs: today) }

    private struct Target: Hashable {
        let id: UUID
        let date: Date
        let path: Set<UUID>
    }

    /// One task can appear in several columns. Only a single visible row
    /// should host inline insertion or receive the navigation scroll.
    private struct RowKey: Hashable {
        let id: UUID
        let day: Date
    }

    private func target(for id: UUID?) -> Target? {
        guard let createdID = id else { return nil }
        for day in days {
            let path = day.outline.path(to: createdID)
            if !path.isEmpty { return Target(id: createdID, date: day.date, path: path) }
        }
        return nil
    }

    var body: some View {
        let frame = RoundedRectangle(cornerRadius: weekly ? WeekStyle.radius : Layout.frameRadius, style: .continuous)
        let destination = target(for: locating)
        ScrollViewReader { proxy in
            Group {
                if let first = days.first {
                    switch scope {
                    case .review where days.count == 1: agenda(first, scheduled: true).id(first.date)
                    case .week, .review: week.id(first.date)
                    case .month: month.id(first.date)
                    case .day: agenda(first, scheduled: true).id(first.date)
                    case .unscheduled: agenda(first, scheduled: false)
                    }
                } else {
                    BlankState(symbol: "calendar", title: "暂无计划", detail: "当前范围内没有任务。")
                }
            }
            // A new store revision can arrive before the projected rows.
            // Wait for a visible destination, then open just its branch.
            .task(id: inline?.entry.id) {
                guard let entry = inline?.entry else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                if let row = target(for: entry.anchor) {
                    proxy.scrollTo(RowKey(id: row.id, day: row.date), anchor: .center)
                } else {
                    proxy.scrollTo(entry.id, anchor: .center)
                }
            }
            .task(id: destination) {
                guard let destination else { return }
                collapsed.subtract(destination.path)
                await Task.yield()
                guard !Task.isCancelled else { return }
                if scope == .month { proxy.scrollTo(destination.date, anchor: .center) }
                else { proxy.scrollTo(RowKey(id: destination.id, day: destination.date), anchor: .center) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .clipShape(frame)
        .overlay {
            frame.strokeBorder(weekly ? WeekStyle.divider : Ink.edge, lineWidth: weekly ? WeekStyle.hairline : MistLayout.separator)
                .allowsHitTesting(false)
        }
    }

    private var week: some View {
        VStack(spacing: .zero) {
            HStack(spacing: .zero) {
                ForEach(days, id: \.date) { day in
                    weekHeader(day).disabled(inline != nil)
                        .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
                }
            }
            if !plain && !weekly { Rectangle().fill(Ink.edge).frame(height: MistLayout.separator) }
            ScrollView {
                HStack(alignment: .top, spacing: .zero) {
                    ForEach(days, id: \.date) { day in
                        weekColumn(day)
                            .frame(minWidth: .zero, maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .background {
            HStack(spacing: .zero) {
                ForEach(days, id: \.date) { day in
                    Rectangle().fill(isToday(day.date) ? Ink.selected.opacity(dayTint) : Color.clear)
                        .overlay(alignment: .leading) {
                            if day.date != days.first?.date {
                                Rectangle().fill(weekly ? WeekStyle.divider : Ink.edge)
                                    .frame(width: weekly ? WeekStyle.hairline : MistLayout.separator)
                            }
                        }
                }
            }.allowsHitTesting(false)
        }
    }

    private func weekHeader(_ day: PlanDay) -> some View {
        let current = isToday(day.date)
        let capacity = dayCapacities[day.date]
        return VStack(alignment: .leading, spacing: MistLayout.compact) {
            Button { selectDay(day.date) } label: {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    HStack(spacing: Layout.taskGap) {
                        Text(Layout.weekday(day.date))
                            .font(weekly ? .system(size: WeekStyle.dayLabel) : .callout)
                            .foregroundStyle(weekly ? WeekStyle.secondary : Ink.secondary)
                        if current {
                            Text("今天").font(.caption).foregroundStyle(Ink.sheet)
                                .padding(.vertical, MistLayout.separator).padding(.horizontal, MistLayout.gap)
                                .background(plain ? Ink.primary : Ink.accent, in: Capsule())
                        }
                    }
                    .frame(height: ControlLayout.iconSize + Layout.secondaryInset)
                    Text(String(calendar.component(.day, from: day.date)))
                        .font(.system(size: weekly ? WeekStyle.dayFont : (plain ? Layout.Plain.dayNumber : Layout.dayNumber),
                                      weight: current ? .semibold : (weekly ? .regular : .medium)))
                        .monospacedDigit()
                        .foregroundStyle(current ? Ink.accent : (weekly ? WeekStyle.date : (plain ? Ink.secondary : Ink.primary)))
                    dayProgress(day.stats).padding(.top, weekly ? WeekStyle.gap : .zero)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看 \(day.date.formatted(Desktop.dateFormat)) 的计划")
            if !weekly, let capacity {
                dayCapacityBar(capacity, date: day.date)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .trailing) {
            // Keep capacity clickable without competing with the task progress
            // directly below the date. Both controls retain their own labels.
            if weekly, let capacity {
                let visible = WeekStyle.showsCapacity(capacity) || hoveredHeader == day.date || capacityFocus == day.date
                dayCapacityBar(capacity, date: day.date)
                    .focused($capacityFocus, equals: day.date)
                    .opacity(visible ? 1 : 0)
                    .accessibilityHidden(false)
                    .padding(.leading, WeekStyle.capacityInset)
            }
        }
        .padding(.horizontal, columnInset)
        .padding(.top, weekly ? WeekStyle.dayTop : columnInset)
        .padding(.bottom, columnInset)
        .overlay(alignment: .topTrailing) {
            if plain {
                Button { add(day.date) } label: {
                    Image(systemName: "plus").font(.system(size: Layout.Plain.addIcon))
                        .frame(width: Layout.Plain.addSize, height: Layout.Plain.addSize)
                        .foregroundStyle(Ink.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(day.date.formatted(Desktop.dateFormat) + Layout.separator + Layout.Plain.newTask)
                .help("在 \(day.date.formatted(Desktop.dateFormat)) 新建任务")
                .padding([.top, .trailing], MistLayout.gap)
                .focused($addFocus, equals: day.date)
                .opacity(!weekly || hoveredHeader == day.date || addFocus == day.date ? 1 : 0)
                .accessibilityHidden(false)
            }
        }
        .onHover { inside in
            if inside { hoveredHeader = day.date }
            else if hoveredHeader == day.date { hoveredHeader = nil }
        }
    }

    private func dayCapacityBar(_ summary: DayCapacitySummary, date: Date) -> some View {
        let tone: Color = {
            if summary.isOverloaded { return Layout.amber }
            if summary.loadRatio > 0.8 { return Ink.accent }
            return Ink.secondary.opacity(0.65)
        }()
        return Button {
            if let selectDayCapacity { selectDayCapacity(date) }
            else { selectDay(date) }
        } label: {
            HStack(spacing: Layout.secondaryInset) {
                if !weekly || !narrowWeek {
                    GeometryReader { geometry in
                        Capsule().fill(Ink.completionTrack)
                            .overlay(alignment: .leading) {
                                Capsule().fill(tone).frame(width: geometry.size.width * summary.loadFraction)
                            }
                    }
                    .frame(height: Layout.capacityHeight).accessibilityHidden(true)
                }
                Text(summary.compactLabel)
                    .foregroundStyle(summary.isOverloaded ? Layout.amber : Ink.secondary)
                    .fontWeight(summary.isOverloaded ? .semibold : .regular)
                    .lineLimit(Layout.secondaryLines)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(1)
                if summary.isOverloaded {
                    Text("!").foregroundStyle(Layout.amber).bold()
                }
            }
            .font(.system(size: Layout.timeSize)).monospacedDigit()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(summary.tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.tooltip)
    }

    @ViewBuilder
    private func weekColumn(_ day: PlanDay) -> some View {
        let targeted = hoveredDropDay.map { calendar.isDate($0, inSameDayAs: day.date) } ?? false
        let conflicting = targeted && activeDraggedItem.map { PlanDeadline.conflicts(day: day.date, due: $0.due) } == true
        let content = weekItems(day)
            .frame(minHeight: 160, alignment: .topLeading)
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: ControlLayout.radius)
                        .strokeBorder(conflicting ? Color.red : Ink.accent, lineWidth: 2)
                        .padding(2)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if conflicting {
                    Text("超过截止日")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, MistLayout.gap)
                        .padding(.vertical, 2)
                        .background(Color.red, in: Capsule())
                        .padding(.top, MistLayout.compact)
                        .allowsHitTesting(false)
                }
            }
        if scope == .week, let onDropTask, inline == nil {
            content.dropDestination(for: PlanDragPayload.self) { payloads, _ in
                hoveredDropDay = nil
                guard let payload = payloads.first else { return false }
                onDropTask(payload, day.date)
                return true
            } isTargeted: { inside in
                if inside { hoveredDropDay = day.date }
                else if hoveredDropDay.map({ calendar.isDate($0, inSameDayAs: day.date) }) == true {
                    hoveredDropDay = nil
                }
            }
        } else {
            content
        }
    }

    private func dayProgress(_ stats: PlanStats) -> some View {
        let value = Layout.progress(finished: stats.finished, total: stats.total)
        let label = stats.total > .zero ? "\(stats.finished)/\(stats.total)" : Layout.valueMissing
        return HStack(spacing: weekly ? WeekStyle.dayCountSpacing : Layout.secondaryInset) {
            if weekly {
                WeekPlanTrack(fraction: value, height: Layout.progressHeight)
            } else {
                GeometryReader { geometry in
                    Capsule().fill(Ink.completionTrack)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Ink.completion).frame(width: geometry.size.width * value)
                        }
                }
                .frame(height: Layout.progressHeight).accessibilityHidden(true)
            }
            Text(label).foregroundStyle(weekly ? WeekStyle.secondary : Ink.secondary).lineLimit(Layout.secondaryLines).layoutPriority(1)
            if stats.extras > .zero {
                Text("+\(stats.extras)").foregroundStyle(Layout.amber).lineLimit(Layout.secondaryLines)
            }
        }
        .font(.system(size: Layout.timeSize)).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("计划完成 \(stats.finished) 项，共 \(stats.total) 项，临时完成 \(stats.extras) 项")
    }

    private func weekItems(_ day: PlanDay) -> some View {
        let rows = visibleRows(day)
        let preview = day.outline.weekPreview(rows, revealing: locating)
        // Keep the per-day preview and disclosure order, but avoid creating
        // seven columns of offscreen controls for the first accessibility pass.
        return LazyVStack(alignment: .leading, spacing: weekly ? WeekStyle.rowGap : (plain ? Layout.Plain.rowGap : Layout.rowGap)) {
            ForEach(preview) { row in
                calendarRow(row, day: day.date, compact: true).id(RowKey(id: row.id, day: day.date))
            }
            if let inline, inline.entry.anchor == nil, let date = inline.entry.day,
               calendar.isDate(day.date, inSameDayAs: date) {
                InlineTaskRow(inline, compact: true, previous: preview.last { $0.depth == .zero }?.item)
                    .id(inline.entry.id)
            }
            if inline == nil && rows.count > Layout.weekPreview {
                Button(Layout.Outline.all(rows.count)) { selectDay(day.date) }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).font(.callout)
            }
            if !plain && inline == nil {
                Button { add(day.date) } label: {
                    HStack(spacing: Layout.taskGap) {
                        Image(systemName: "plus").frame(width: Layout.statusSize)
                        Text("添加").lineLimit(Layout.secondaryLines)
                    }
                    .font(.callout).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, minHeight: ControlLayout.height, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("在 \(day.date.formatted(Desktop.dateFormat)) 新建任务")
            }
        }
        .padding(.horizontal, columnInset).padding(.vertical, weekly ? WeekStyle.gap : (plain ? Layout.secondaryInset : Layout.rowGap))
    }

    private var month: some View {
        let rows = Layout.monthRows(days)
        return VStack(spacing: .zero) {
            HStack(spacing: .zero) {
                ForEach(days.prefix(Layout.daysPerWeek), id: \.date) { day in
                    Text(Layout.weekday(day.date)).font(.callout).foregroundStyle(Ink.secondary)
                        .frame(minWidth: .zero, maxWidth: .infinity)
                }
            }
            .frame(height: Layout.monthBarHeight).background(plain ? Ink.sheet : Ink.chrome)
            GeometryReader { area in
                let height = max(Layout.monthDayHeight, area.size.height / CGFloat(max(rows.count, 1)))
                ScrollView {
                    VStack(spacing: .zero) {
                        ForEach(rows.indices, id: \.self) { row in
                            HStack(spacing: .zero) {
                                ForEach(rows[row], id: \.date) { day in
                                    monthCell(day)
                                        .frame(minWidth: .zero, maxWidth: .infinity)
                                        .frame(height: height)
                                        .overlay(alignment: .leading) {
                                            if day.date != rows[row].first?.date {
                                                Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
                                            }
                                        }
                                        .id(day.date)
                                }
                            }.overlay(alignment: .top) {
                                Rectangle().fill(Ink.edge).frame(height: MistLayout.separator)
                            }
                        }
                    }
                }
            }
        }
    }

    private func monthCell(_ day: PlanDay) -> some View {
        let inside = calendar.isDate(day.date, equalTo: focus, toGranularity: .month)
        let current = isToday(day.date)
        let created = createdID.map { id in day.items.contains { $0.id == id } } ?? false
        let date = calendar.component(.day, from: day.date)
        return Button { selectDay(day.date) } label: {
            VStack(alignment: .leading, spacing: Layout.secondaryInset) {
                HStack(spacing: Layout.secondaryInset) {
                    Text(String(date)).font(.headline).monospacedDigit()
                        .foregroundStyle(current ? Ink.sheet : (inside ? Ink.primary : Ink.secondary))
                        .frame(width: ControlLayout.height, height: ControlLayout.height)
                        .background(current ? Ink.accent : Color.clear, in: Circle())
                    Spacer(minLength: .zero)
                    if !day.items.isEmpty {
                        Text("\(day.items.count) 项").font(.caption).foregroundStyle(Ink.secondary)
                            .lineLimit(Layout.secondaryLines)
                    }
                }
                dayProgress(day.stats)
            }
            .padding(.horizontal, Layout.columnInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(current ? Ink.selected.opacity(dayTint) : (inside ? Ink.sheet : Ink.chrome))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay {
            if created {
                RoundedRectangle(cornerRadius: Layout.secondaryInset)
                    .strokeBorder(Ink.accent, lineWidth: Layout.secondaryInset)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityValue(created ? Layout.created : "")
        .help("\(day.date.formatted(Desktop.dateFormat)) · \(day.items.count) 项任务")
    }

    @ViewBuilder private func agenda(_ day: PlanDay, scheduled: Bool) -> some View {
        let value = scheduled ? day.date : nil
        if day.items.isEmpty && inline == nil {
            VStack(spacing: .zero) {
                BlankState(symbol: scheduled ? "calendar" : "tray",
                           title: onlyUnfinished ? PlannerLayout.noUnfinished : (scheduled ? "当天没有任务" : "没有未排期任务"),
                           detail: onlyUnfinished ? PlannerLayout.unfinishedHelp : "可新建任务，或调整筛选范围。")
                let create = Button(Layout.add) { add(value) }
                if plain { create.paperAction() }
                else { create.mistPrimaryAction() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: .zero) {
                    let rows = visibleRows(day)
                    ForEach(rows) { row in
                        calendarRow(row, day: day.date, compact: false)
                            .padding(.vertical, Layout.columnInset)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(Ink.edge).frame(height: MistLayout.separator)
                            }
                            .id(RowKey(id: row.id, day: day.date))
                    }
                    if let inline {
                        if inline.entry.anchor == nil {
                            InlineTaskRow(inline, previous: rows.last { $0.depth == .zero }?.item).id(inline.entry.id)
                        }
                    } else {
                        Button { add(value) } label: { Label(Layout.add, systemImage: "plus") }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                            .padding(.vertical, Layout.agendaInset)
                    }
                }
                .padding(.horizontal, Layout.agendaInset)
            }
        }
    }

    private func visibleRows(_ day: PlanDay) -> [PlanCalendarOutline.Row] {
        day.outline.visible(collapsed: collapsed)
    }

    private func calendarRow(_ row: PlanCalendarOutline.Row, day: Date, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            // A parent on another date is context, never a second assignment
            // or a drag/inline target on this date.
            if row.depth == .zero, let parent = hierarchy.parentTitle(of: row.id) {
                PlannerParentCaption(title: parent).padding(.bottom, Layout.secondaryInset)
            }
            let rowCard = card(row, day: day, compact: compact).disabled(inline != nil)
            if scope == .week, compact, inline == nil, let dragAccess, dragAccess.canMove(row.item) {
                rowCard.draggable(PlanDragPayload(
                    sessionID: dragSession,
                    storeGeneration: storeGeneration,
                    taskID: row.item.id,
                    fromBacklog: false
                )) {
                    onDragStart?(row.item)
                    return Text(verbatim: row.item.title)
                        .font(.callout)
                        .padding(.horizontal, MistLayout.interval)
                        .padding(.vertical, MistLayout.compact)
                        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
            } else {
                rowCard
            }
            if let inline, inline.entry.anchor == row.id, target(for: row.id)?.date == day {
                InlineTaskRow(inline, depth: row.depth, compact: compact)
            }
        }
    }

    private func card(_ row: PlanCalendarOutline.Row, day: Date, compact: Bool) -> some View {
        typealias Outline = Layout.Outline
        let item = row.item
        let folded = collapsed.contains(row.id)
        let indent = compact ? Outline.compactIndent : Outline.indent
        let depth = min(row.depth, compact ? Outline.compactLevels : Outline.levels)
        let gap = compact ? (plain ? Layout.Plain.taskGap : Layout.taskGap) : Layout.columnInset
        return VStack(alignment: .leading, spacing: Layout.secondaryInset) {
            PlanCalendarTaskRow(item: item, today: today, group: group, projectLabels: projectLabels, compact: compact, review: scope == .review,
                                weekly: scope == .week, running: runningIDs.contains(item.id),
                                phase: executionPhases[item.id]?.onReservationDay(day, item: item, now: today),
                                reservations: scope == .review ? nil : PlanCalendarReservations(item, on: day),
                                edit: { edit(item) }, toggle: { toggle(item) }, reveal: { reveal(item) },
                                omniEnabled: omniEnabled, completion: completion,
                                isContext: row.isContext, schedule: row.schedule, hasDisclosure: row.childCount > .zero,
                                showOrigin: mixedCustomer || showOrigins, justCreated: row.id == createdID,
                                availability: availabilities[item.id] ?? .available,
                                estimatedMinutes: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
                                isWeeklyFocus: weeklyFocusIDs.contains(item.id),
                                toggleWeeklyFocus: onToggleWeeklyFocus.map { action in { action(item) } },
                                quickReschedule: quickReschedule.map { action in { day, reason in action(item, day, reason) } },
                                changeProgress: changeProgress.map { action in { action(item) } })
            if row.childCount > .zero {
                let label = Outline.children(row.childCount)
                let action = (folded ? Outline.expandLabel : Outline.collapseLabel) + label
                Button {
                    if folded {
                        collapsed.remove(row.id)
                    } else {
                        if days.contains(where: { $0.outline.hides(createdID, collapsing: row.id) }) {
                            onHideHighlight?()
                        }
                        collapsed.insert(row.id)
                    }
                } label: {
                    HStack(spacing: Layout.secondaryInset) {
                        Image(systemName: folded ? Outline.expand : Outline.collapse)
                        Text(label).monospacedDigit()
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(Ink.accent)
                    .frame(minHeight: Layout.statusSize).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(action)
                .accessibilityLabel(action + Layout.separator + item.title)
                .padding(.leading, Layout.statusSize + gap)
            }
        }
        .padding(.leading, CGFloat(depth) * indent)
        .background {
            if row.id == createdID {
                RoundedRectangle(cornerRadius: MistLayout.gap)
                    .fill(Ink.selected)
                    .overlay {
                        RoundedRectangle(cornerRadius: MistLayout.gap)
                            .strokeBorder(Ink.accent, lineWidth: MistLayout.separator)
                    }
                    .padding(-Layout.highlightInset)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) {
            if depth > .zero {
                Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
                    .padding(.leading, CGFloat(depth - 1) * indent + Layout.secondaryInset)
                    .allowsHitTesting(false)
            }
        }
    }
}
