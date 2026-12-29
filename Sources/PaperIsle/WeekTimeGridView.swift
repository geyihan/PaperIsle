import SwiftUI
import AppKit
import OSLog
import IsleCore

private enum WeekCalendarUI {
    static let inset: CGFloat = 2, stripe: CGFloat = 3, titleHeight: CGFloat = 32
    static let minimumLabelHeight: CGFloat = 12, minScale = CGFloat(0.75)
    static let createClicks = 2, untimedPreview = 3, multilineCount = 2
    static let clockHeight: CGFloat = 28, multilineHeight: CGFloat = 42, compactWidth: CGFloat = 32
    static let maxGapRatio: CGFloat = 0.12
    static let timeFormat = "%02d:%02d", range = "–"
    static let partial = "部分日历不可用，暂时无法读取会议详情"
    static let releaseCheck: Duration = .milliseconds(150)
    static func summary(allDay: Int, timed: Int) -> String {
        allDay > .zero ? "\(MeetingUI.allDay) \(allDay)" : "日程 \(timed)"
    }
    static func counts(allDay: Int, timed: Int) -> String { "全天 \(allDay) 项，定时 \(timed) 项" }
}

/// Retain only the anonymous fields required by the grid, including in VoiceOver and tooltips.
struct WeekGridCalendar: Equatable {
    struct Slot: Identifiable, Equatable {
        let id: String
        let start: Int
        let end: Int
        let color: PlaceRGB?
        let displayOnly: Bool

        var label: String { displayOnly ? TimelineCalendarLabel.displayOnly : TimelineCalendarLabel.busy }

        init?(_ block: DayTimelineMeetingBlock) {
            guard !block.id.isEmpty, block.startMinute >= .zero,
                  block.endMinute > block.startMinute, block.endMinute <= PlanClock.minutesPerDay else { return nil }
            id = block.id
            start = block.startMinute
            end = block.endMinute
            color = block.color
            displayOnly = block.displayOnly
        }

        var time: String {
            func label(_ minute: Int) -> String {
                String(format: WeekCalendarUI.timeFormat, minute / PlanClock.minutesPerHour, minute % PlanClock.minutesPerHour)
            }
            return label(start) + WeekCalendarUI.range + label(end)
        }
    }

    let date: Date
    let slots: [Slot]
    let allDayCount: Int
    let tint: PlaceRGB?

    init?(date: Date, snapshot: DayTimelineSnapshot?, enabled: Bool) {
        guard enabled, let snapshot, snapshot.date == date else { return nil }
        let timed = snapshot.meetingBlocks.compactMap(Slot.init)
        let allDay = snapshot.allDayMeetings.filter { $0.isAllDay && $0.end > $0.start }
        guard !timed.isEmpty || !allDay.isEmpty else { return nil }
        self.date = date
        slots = timed
        allDayCount = allDay.count
        // The chip represents all-day entries first, or timed entries when none are all-day.
        if let first = allDay.first {
            tint = allDay.allSatisfy { $0.color == first.color } ? first.color : nil
        } else {
            let color = timed.first?.color
            tint = timed.allSatisfy { $0.color == color } ? color : nil
        }
    }

    var summary: String { WeekCalendarUI.summary(allDay: allDayCount, timed: slots.count) }
    func label(_ slot: Slot? = nil, detailsAvailable: Bool = true) -> String {
        let detail = slot?.time ?? WeekCalendarUI.counts(allDay: allDayCount, timed: slots.count)
        let action = detailsAvailable ? MeetingUI.title : WeekCalendarUI.partial
        return [date.formatted(Desktop.dateFormat), slot?.label ?? TimelineCalendarLabel.summary, detail, action]
            .joined(separator: PlanCalendarLayout.separator)
    }
    func window(_ slot: Slot? = nil) -> MeetingWindow { MeetingWindow(date: date, minute: slot?.start) }
}

/// Multi-day hourly time grid for Week View, reusing `DayTimelineLayout`.
/// Supports 7-day full week or 5-weekday compact mode on narrow windows (< 960 pt).
struct WeekTimeGridView: View {
    private typealias Layout = PlanCalendarLayout
    let days: [PlanDay]
    let today: Date
    let allItems: [PlanItem]
    let snapshots: [Date: DayTimelineSnapshot]
    let settings: PlanCapacitySettings
    let dayCapacities: [Date: DayCapacitySummary]
    let dragAccess: GanttMove.Access
    let storeGeneration: UUID
    let availableWidth: CGFloat
    let selectDay: (Date) -> Void
    let edit: (PlanItem) -> Void
    let toggle: (PlanItem) -> Void
    let createAt: (Date, PlanClock?) -> Void
    let commitBlock: (DayTimelineTimeProposal) -> Void

    var fixedNow: Date?
    var meetingWorkspace: Workspace? = nil
    var calendarVisible = false
    var keyboardFocus: UUID? = nil
    var catalog: OmniCatalog? = nil
    var backlogSession: UUID? = nil
    var backlogItems: [PlanItem] = []
    var backlogRemainders: [UUID: PlanRemainder] = [:]
    var previewRemainder: ((PlanItem, Date) -> Void)? = nil
    var activeBacklogItem: PlanItem? = nil
    var onDropFinished: () -> Void = {}
    var onDropProblem: (String) -> Void = { _ in }
    var runningIDs: Set<UUID> = []
    var executionPhases: [UUID: PlanExecution.Phase] = [:]
    var hierarchy: PlannerListHierarchy = .empty
    var togglePin: ((PlanItem, UUID?, UUID) -> Void)? = nil
    var suggestBlock: ((DayTimelineTimeProposal) -> Void)? = nil
    @UIState private var meetingWindow: MeetingWindow?

    @AppStorage("PaperIsle.week.fiveDayMode") private var fiveDayPreferred = false
    @UIState private var untimedExpanded = false
    @UIState private var dragSession = UUID()
    @UIState private var activeGridItem: PlanItem?
    @UIState private var activeGridPart: UUID?
    @UIState private var resizingID: DayTimelineBlock.GridID?
    @UIState private var resizeMinutes: Int?
    @UIState private var dragBounds: GanttDateBounds?
    @UIState private var delivery = WeekGridDrop.Delivery.idle

    private var dragSource: PlanItem? { activeBacklogItem ?? activeGridItem }

    private let hourHeight: CGFloat = 52
    private let gutterWidth: CGFloat = 46
    private var totalHeight: CGFloat { hourHeight * 24 }
    private var calendar: Calendar { PlanPolicy.calendar }
    private var narrow: Bool { availableWidth < 960 }
    private var detailsAvailable: Bool { calendarVisible && meetingWorkspace != nil }
    private var untimedLimit: Int? { untimedExpanded ? nil : WeekCalendarUI.untimedPreview }
    private var displayedDays: [PlanDay] {
        (narrow && fiveDayPreferred) ? Array(days.prefix(5)) : days
    }

    var body: some View {
        let visibleDays = displayedDays
        let schedules = visibleDays.reduce(into: [Date: WeekGridCalendar]()) { result, day in
            result[day.date] = WeekGridCalendar(date: day.date, snapshot: snapshots[day.date], enabled: calendarVisible)
        }
        let visibleTasks = visibleDays.reduce(into: Set<UUID>()) { ids, day in
            ids.formUnion(TimelineVisibleTasks.ids(snapshots[day.date], limit: untimedLimit))
        }
        let timedFocus: DayTimelineBlock.GridID? = keyboardFocus.flatMap { selected in
            for day in visibleDays {
                if let id = snapshots[day.date]?.firstGridID(for: selected) { return id }
            }
            return nil
        }
        let frame = RoundedRectangle(cornerRadius: Layout.frameRadius, style: .continuous)

        VStack(spacing: .zero) {
            gridHeader(visibleDays)
            Divider()
            untimedStrip(visibleDays, schedules: schedules)
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: .zero) {
                        timeRuler
                        ForEach(visibleDays, id: \.date) { day in
                            let snap = snapshots[day.date]
                            dayColumn(day: day, snapshot: snap, schedule: schedules[day.date])
                                .frame(minWidth: .zero, maxWidth: .infinity)
                                .overlay(alignment: .leading) {
                                    Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
                                }
                        }
                    }
                    .frame(height: totalHeight)
                    .overlay(alignment: .topLeading) {
                        VStack(spacing: .zero) {
                            Color.clear
                                .frame(height: DayTimelineLayout.y(
                                    forMinute: max(0, settings.workdayStart.totalMinutes - 30),
                                    hourHeight: hourHeight
                                ))
                            Color.clear
                                .frame(height: 1)
                                .id("week-grid-start")
                        }
                        .allowsHitTesting(false)
                    }
                }
                .task {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if let timedFocus { proxy.scrollTo(timedFocus, anchor: .center) }
                    else { proxy.scrollTo("week-grid-start", anchor: .top) }
                }
                .onChange(of: timedFocus) { _, selected in
                    if let selected { proxy.scrollTo(selected, anchor: .center) }
                }
            }
        }
        .preference(key: TimelineVisibleTasks.self, value: visibleTasks)
        .background(Ink.sheet)
        .clipShape(frame)
        .overlay { frame.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        .onChange(of: storeGeneration) { _, _ in resetDropSession() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            cancelResize()
        }
        .onKeyPress(.escape) {
            guard resizingID != nil else { return .ignored }
            cancelResize()
            return .handled
        }
        .onChange(of: delivery) { _, state in
            guard case .received(let drop) = state, delivery == state else { return }
            accept(drop, visibleTasks: visibleTasks, dates: visibleDays.map(\.date))
        }
        .task(id: dragSource?.id) {
            guard let dragSource else { return }
            // Build the ancestry index once per drag, never for each pointer update.
            dragBounds = try? GanttDateBounds.timeBlock(for: dragSource, items: allItems, catalog: catalog)
            // AppKit does not report an Esc or a release outside the window to a drop target.
            do {
                repeat { try await Task.sleep(for: WeekCalendarUI.releaseCheck) }
                while NSEvent.pressedMouseButtons != .zero
                try Task.checkCancellation()
                finishDrag()
            } catch { return }
        }
        .onDisappear { resetDropSession() }
        .sheet(item: $meetingWindow) { window in
            if calendarVisible, let meetingWorkspace { MeetingPanel(model: meetingWorkspace, window: window).paperTint() }
        }
        .onChange(of: visibleDays.map(\.date)) { _, _ in
            meetingWindow = nil
            resetDropSession()
        }
        .onChange(of: detailsAvailable) { _, _ in meetingWindow = nil }
    }

    private func finishDrag() {
        activeGridItem = nil
        activeGridPart = nil
        dragBounds = nil
        if activeBacklogItem != nil { onDropFinished() }
    }

    private func resetDropSession() {
        cancelResize()
        finishDrag()
        delivery = .idle
        dragSession = UUID()
    }

    private func cancelResize() {
        resizingID = nil
        resizeMinutes = nil
    }

    private func accept(_ drop: WeekGridDrop.Receipt, visibleTasks: Set<UUID>, dates: [Date]) {
        finishDrag()
        delivery = .idle
        do {
            if let payload = drop.payload, payload.sessionID == backlogSession,
               let shown = backlogRemainders[payload.taskID] {
                guard let previewRemainder else { throw WeekGridDrop.stale }
                let target = try WeekGridDrop.resolveRemainder(drop, gridSession: dragSession,
                    backlogSession: backlogSession, backlogItems: backlogItems, visibleDates: dates,
                    items: allItems, version: storeGeneration, access: dragAccess, settings: settings,
                    displayed: shown, now: .now)
                PlanArchivePolicy.log.debug("Week grid remainder preview requested")
                previewRemainder(target.item, target.start)
                return
            }
            var visibleBlocks = Set<DayTimelineBlock.GridID>()
            if drop.payload?.partID != nil {
                for day in dates {
                    if let column = snapshots[day] { visibleBlocks.formUnion(column.timedBlocks.map(\.gridID)) }
                }
            }
            guard let proposal = try WeekGridDrop.resolve(drop, gridSession: dragSession,
                backlogSession: backlogSession, backlogItems: backlogItems, visibleTasks: visibleTasks,
                visibleDates: dates, items: allItems, version: storeGeneration, access: dragAccess,
                catalog: catalog, settings: settings, visibleBlocks: visibleBlocks) else { return }
            PlanArchivePolicy.log.debug("Week grid time proposed, rail=\(drop.payload?.sessionID == backlogSession, privacy: .public)")
            commitBlock(proposal)
        } catch {
            PlanArchivePolicy.log.warning("Week grid drop rejected before schedule confirmation")
            onDropProblem((error as? Problem)?.message ?? WeekGridDrop.stale.message)
        }
    }

    private func capacityLabel(_ summary: DayCapacitySummary) -> some View {
        Text(summary.compactLabel)
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(PlannerLayout.periodScale)
            .foregroundStyle(summary.isOverloaded ? Layout.amber : Ink.secondary)
    }

    private func gridHeader(_ visibleDays: [PlanDay]) -> some View {
        HStack(spacing: .zero) {
            Group {
                if narrow {
                    Button(fiveDayPreferred ? "5天" : "7天") { fiveDayPreferred.toggle() }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Ink.accent)
                        .help("切换 5 工作日 / 7 整周时间网格")
                } else {
                    Text("时间").font(.caption2).foregroundStyle(Ink.secondary)
                }
            }
            .frame(width: gutterWidth)

            ForEach(visibleDays, id: \.date) { day in
                let isToday = calendar.isDate(day.date, inSameDayAs: today)
                let cap = dayCapacities[day.date]
                Button { selectDay(day.date) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(Layout.weekday(day.date)).font(.caption).foregroundStyle(Ink.secondary)
                            Text(String(calendar.component(.day, from: day.date)))
                                .font(.callout.weight(isToday ? .bold : .medium))
                                .monospacedDigit()
                                .foregroundStyle(isToday ? Ink.accent : Ink.primary)
                            Spacer(minLength: 0)
                            if !narrow, let cap { capacityLabel(cap) }
                        }
                        if narrow, let cap { capacityLabel(cap) }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
                    .background(isToday ? Ink.selected.opacity(0.3) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(day.date.formatted(Desktop.dateFormat)))
                .accessibilityValue(Text(cap?.tooltip ?? PlanCalendarLayout.valueMissing))
                .overlay(alignment: .leading) { Rectangle().fill(Ink.edge).frame(width: MistLayout.separator) }
            }
        }
        .background(Ink.chrome)
    }

    private func untimedStrip(_ visibleDays: [PlanDay], schedules: [Date: WeekGridCalendar]) -> some View {
        let maxCount = visibleDays.map { snapshots[$0.date]?.untimedItems.count ?? 0 }.max() ?? 0
        let limit = untimedLimit ?? maxCount
        return HStack(alignment: .top, spacing: .zero) {
            VStack(spacing: 2) {
                Text("全天").font(.caption2).foregroundStyle(Ink.secondary)
                if maxCount > WeekCalendarUI.untimedPreview {
                    Button(untimedExpanded ? "收起" : "+\(maxCount - WeekCalendarUI.untimedPreview)") { untimedExpanded.toggle() }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(Ink.accent)
                }
            }
            .frame(width: gutterWidth)
            .padding(.top, 4)

            ForEach(visibleDays, id: \.date) { day in
                let items = snapshots[day.date]?.untimedItems ?? []
                let shown = Array(items.prefix(limit))
                VStack(alignment: .leading, spacing: 3) {
                    if let schedule = schedules[day.date] { calendarSummary(schedule) }
                    ForEach(shown) { item in untimedChip(item) }
                    if items.count > limit {
                        Text("+\(items.count - limit) 项").font(.caption2).foregroundStyle(Ink.secondary)
                    }
                }
                .padding(4)
                .frame(minWidth: .zero, maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                .overlay(alignment: .leading) { Rectangle().fill(Ink.edge).frame(width: MistLayout.separator) }
            }
        }
        .background(Ink.paper)
    }

    private func taskTitle(_ mark: PlanCalendarMark, compact: Bool = false, lines: Int = Layout.secondaryLines,
                           part: DayTimelineBlock.Part? = nil) -> some View {
        HStack(spacing: WeekCalendarUI.inset) {
            if let part {
                Text(verbatim: part.counter)
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(Ink.accent)
                    .lineLimit(Layout.secondaryLines)
                    .minimumScaleFactor(WeekCalendarUI.minScale)
            } else {
                Image(systemName: mark.glyph)
                    .font(.caption2)
                    .foregroundStyle(mark.symbolTone)
                    .accessibilityHidden(true)
            }
            if !compact {
                TimelineTaskTitle(item: mark.item, hierarchy: hierarchy)
                    .foregroundStyle(mark.item.status == .done ? Ink.secondary : Ink.primary)
                    .strikethrough(mark.item.status == .done)
                    .lineLimit(lines)
                    .minimumScaleFactor(WeekCalendarUI.minScale)
                    .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func untimedChip(_ item: PlanItem) -> some View {
        let mark = PlanCalendarMark(item: item, today: today, running: runningIDs.contains(item.id))
        let label = [mark.stateLabel, hierarchy.timelineLabel(item.title, for: item.id)].joined(separator: Layout.separator)
        let frame = RoundedRectangle(cornerRadius: Layout.secondaryInset)
        let chip = Button { edit(item) } label: {
            taskTitle(mark)
                .font(.caption2)
                .padding(.horizontal, Layout.secondaryInset)
                .padding(.vertical, WeekCalendarUI.inset)
                .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .background(Ink.sheet, in: frame)
                .overlay { frame.strokeBorder(Ink.edge, lineWidth: MistLayout.separator) }
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(Text(verbatim: label))
        .timelineFocus(item, selected: keyboardFocus)
        .contextMenu { PlanCalendarSyncButton(item: item) }
        if item.scheduleParts == nil && dragAccess.canSchedule(item) {
            chip.weekTaskDrag(PlanDragPayload(
                sessionID: dragSession, storeGeneration: storeGeneration,
                taskID: item.id, fromBacklog: true
            ), item: item) { activeGridPart = nil; activeGridItem = $0 }
        } else {
            chip
        }
    }

    private var timeRuler: some View {
        Canvas { context, size in
            for hour in 0..<24 {
                let y = CGFloat(hour) * hourHeight
                let label = Text(String(format: "%02d:00", hour))
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(Ink.secondary)
                context.draw(label, at: CGPoint(x: size.width - 5, y: y + 6), anchor: .trailing)
            }
        }
        .frame(width: gutterWidth, height: totalHeight)
        .allowsHitTesting(false)
    }

    private func showMeeting(_ window: MeetingWindow) {
        guard detailsAvailable, CalendarBusyFeed.enabled, CalendarBusyFeed.readable else { return }
        meetingWindow = window
    }

    /// The day action remains reachable even when a task covers the entire busy interval.
    private func calendarSummary(_ schedule: WeekGridCalendar) -> some View {
        let color = schedule.tint?.color ?? Ink.accent
        let label = schedule.label(detailsAvailable: detailsAvailable)
        return Button { showMeeting(schedule.window()) } label: {
            ViewThatFits(in: .horizontal) {
                Label(schedule.summary, systemImage: MeetingUI.symbol)
                Text(verbatim: schedule.summary)
                    .minimumScaleFactor(WeekCalendarUI.minScale)
            }
            .font(.caption2.monospacedDigit())
            .lineLimit(Layout.secondaryLines)
            .foregroundStyle(Ink.primary)
            .padding(.horizontal, Layout.secondaryInset)
            .padding(.vertical, WeekCalendarUI.inset)
            .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(GanttDragUI.tint), in: RoundedRectangle(cornerRadius: Layout.secondaryInset))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!detailsAvailable)
        .accessibilityLabel(Text(verbatim: label))
        .help(label)
    }

    private func calendarBlock(_ slot: WeekGridCalendar.Slot, schedule: WeekGridCalendar, width: CGFloat) -> some View {
        let y = DayTimelineLayout.y(forMinute: slot.start, hourHeight: hourHeight)
        let height = min(totalHeight - y, DayTimelineLayout.height(forDuration: slot.end - slot.start, hourHeight: hourHeight))
        let color = slot.color?.color ?? Ink.accent
        let label = schedule.label(slot, detailsAvailable: detailsAvailable)
        return Button { showMeeting(schedule.window(slot)) } label: {
            HStack(spacing: WeekCalendarUI.inset) {
                Rectangle().fill(color).frame(width: WeekCalendarUI.stripe)
                if height >= WeekCalendarUI.minimumLabelHeight {
                    VStack(alignment: .leading, spacing: .zero) {
                        Text(verbatim: slot.time).monospacedDigit()
                        if height >= WeekCalendarUI.titleHeight { Text(slot.label) }
                    }
                    .font(.caption2)
                    .lineLimit(Layout.secondaryLines)
                    .minimumScaleFactor(WeekCalendarUI.minScale)
                    .foregroundStyle(Ink.primary)
                }
            }
            .frame(width: max(.zero, width - Layout.secondaryInset), height: height, alignment: .leading)
            .background(color.opacity(GanttDragUI.tint))
            .clipShape(RoundedRectangle(cornerRadius: Layout.secondaryInset))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!detailsAvailable)
        .accessibilityLabel(Text(verbatim: label))
        .help(label)
        .offset(x: WeekCalendarUI.inset, y: y)
    }

    private func dayColumn(day: PlanDay, snapshot: DayTimelineSnapshot?, schedule: WeekGridCalendar?) -> some View {
        let startY = DayTimelineLayout.y(forMinute: settings.workdayStart.totalMinutes, hourHeight: hourHeight)
        let endY = DayTimelineLayout.y(forMinute: settings.workdayEnd.totalMinutes, hourHeight: hourHeight)
        return GeometryReader { geo in
            let colW = geo.size.width
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(count: WeekCalendarUI.createClicks) { location in
                        let minute = DayTimelineLayout.snappedMinute(forY: location.y, hourHeight: hourHeight)
                        createAt(day.date, PlanClock(hour: minute / PlanClock.minutesPerHour,
                                                     minute: minute % PlanClock.minutesPerHour))
                    }
                // Workday shading + hour lines
                VStack(spacing: .zero) {
                    GanttPalette.weekend.opacity(0.4).frame(height: startY)
                    Color.clear.frame(height: max(0, endY - startY))
                    GanttPalette.weekend.opacity(0.4).frame(height: max(0, totalHeight - endY))
                }
                .allowsHitTesting(false)

                Canvas { context, size in
                    for hour in 0...24 {
                        let y = CGFloat(hour) * hourHeight
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(path, with: .color(Ink.edge.opacity(0.55)), lineWidth: 0.5)
                    }
                }
                .allowsHitTesting(false)

                if let schedule {
                    ForEach(schedule.slots) { slot in
                        calendarBlock(slot, schedule: schedule, width: colW)
                    }
                }
                if let snapshot {
                    ForEach(snapshot.timedBlocks, id: \.gridID) { block in
                        let slotW = block.columnCount > .zero ? max(.zero, colW - Layout.secondaryInset) / CGFloat(block.columnCount) : .zero
                        let gap = min(WeekCalendarUI.inset, slotW * WeekCalendarUI.maxGapRatio)
                        let x = WeekCalendarUI.inset + CGFloat(block.column) * slotW
                        let y = DayTimelineLayout.y(forMinute: block.startMinute, hourHeight: hourHeight)
                        let h = DayTimelineLayout.blockHeight(for: block, hourHeight: hourHeight,
                            preview: resizingID == block.gridID ? resizeMinutes : nil)
                        gridBlock(block, day: day.date, width: slotW - gap, height: h)
                            .offset(x: x, y: y)
                    }
                }
                TimelineNowIndicator(day: day.date, hourHeight: hourHeight, fixedDate: fixedNow)
            }
            .contentShape(Rectangle())
            .modifier(WeekGridDropTarget(day: day.date, snapshot: snapshot, calendarVisible: calendarVisible,
                source: dragSource, partID: activeBacklogItem == nil ? activeGridPart : nil,
                remainder: activeBacklogItem.flatMap { backlogRemainders[$0.id] },
                bounds: dragBounds, catalog: catalog, settings: settings, session: dragSession,
                hourHeight: hourHeight, delivery: $delivery))
        }
    }

    @ViewBuilder
    private func gridBlock(_ block: DayTimelineBlock, day: Date, width: CGFloat, height: CGFloat) -> some View {
        let item = block.item
        let canEdit = dragAccess.canSchedule(item)
        let phase = block.reservationPhase(executionPhases[item.id], at: fixedNow ?? today)
        let mark = PlanCalendarMark(item: item, today: today, running: runningIDs.contains(item.id), phase: phase)
        let compact = width < WeekCalendarUI.compactWidth
        let lines = height >= WeekCalendarUI.multilineHeight ? WeekCalendarUI.multilineCount : Layout.secondaryLines
        let label = [day.formatted(Desktop.dateFormat), block.part?.label, block.timeRangeLabel, mark.stateLabel,
                     block.pinnedOnGrid ? GridPartLabel.pinned : nil,
                     block.overlapsVisibleTask ? GridPartLabel.overlap : nil,
                     block.overlappingMeetings.isEmpty ? nil : MeetingSchedule.warning]
            .compactMap { $0 }.joined(separator: Layout.separator)
        let preview = resizingID == block.gridID ? resizeMinutes : nil
        let overlap = preview.flatMap { duration in
            snapshots[day]?.overlapMinutes(excluding: block.gridID, start: block.startMinute,
                minutes: duration, calendarVisible: calendarVisible, settings: settings)
        } ?? .zero
        let highlight = preview == nil ? block.overlapsVisibleTask || !block.overlappingMeetings.isEmpty : overlap > .zero
        let color = highlight ? Layout.amber : Ink.accent.opacity(0.7)
        let card = VStack(alignment: .leading, spacing: 1) {
            if height >= WeekCalendarUI.minimumLabelHeight || block.part == nil {
                HStack(spacing: WeekCalendarUI.inset) {
                    if block.pinnedOnGrid {
                        Image(systemName: GridPartLabel.lock).accessibilityLabel(GridPartLabel.pinned)
                    }
                    taskTitle(mark, compact: compact, lines: lines, part: block.part)
                }.font(.caption.weight(.medium))
            }
            if !compact && height >= WeekCalendarUI.clockHeight {
                let clock = overlap > .zero ? GridPartLabel.warning(overlap)
                    : preview.map(PlanTimeModel.formatMinutes) ?? block.startClock.label
                TimelineReservationLabel(text: clock, phase: preview == nil ? phase : nil)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Ink.secondary)
                    .lineLimit(Layout.secondaryLines)
                    .minimumScaleFactor(WeekCalendarUI.minScale)
            }
        }
        .padding(.horizontal, compact ? .zero : Layout.secondaryInset)
        .padding(.vertical, height < WeekCalendarUI.clockHeight ? .zero : WeekCalendarUI.inset)
        .frame(width: width, height: height, alignment: compact ? .center : .topLeading)
        .clipped()
        .background(Ink.selected.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(block.exceedsDue ? Color.red : color, lineWidth: 1)
        }
        .opacity(block.availability.isAvailable || item.status == .done ? 1.0 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { edit(item) }
        .contextMenu {
            Button("查看详情") { edit(item) }
            if block.showsCalendarAction { PlanCalendarSyncButton(item: item) }
            if canEdit {
                GridPartMenu(block: block, day: day, version: storeGeneration, togglePin: togglePin,
                             suggest: suggestBlock)
            }
            if canEdit && block.part == nil {
                Button("清除时刻") {
                    commitBlock(DayTimelineTimeProposal(
                        item: item, targetDay: day, targetClock: nil,
                        targetEstimatedMinutes: nil, version: storeGeneration
                    ))
                }
            }
        }
        .help(hierarchy.timelineLabel(item.title, for: item.id) + Layout.separator + label)
        .modifier(TimelineBlockControls(block: block, stateLabel: hierarchy.timelineLabel(mark.stateLabel, for: item.id),
                                        day: day, version: storeGeneration,
                                        editable: canEdit && block.part == nil, edit: edit, commit: commitBlock))
        .timelineFocus(item, selected: keyboardFocus)
        .id(block.gridID)

        if canEdit {
            ZStack(alignment: .bottom) {
                card.weekTaskDrag(PlanDragPayload(
                    sessionID: dragSession, storeGeneration: storeGeneration,
                    taskID: item.id, fromBacklog: false, partID: block.part?.id
                ), item: item) {
                    activeGridPart = block.part?.id
                    activeGridItem = $0
                }
                if block.part != nil,
                   DayTimelineLayout.blockHeight(for: block, hourHeight: hourHeight) >= GridPartLabel.minimumHeight {
                    GridPartResizeHandle(block: block, width: width, hourHeight: hourHeight, preview: { minutes in
                        resizingID = block.gridID
                        resizeMinutes = minutes
                    }, commit: { minutes in
                        guard resizingID == block.gridID else { cancelResize(); return }
                        cancelResize()
                        guard minutes != block.durationMinutes else { return }
                        commitBlock(block.proposal(day: day, version: storeGeneration, duration: minutes))
                    })
                }
            }
        } else {
            card
        }
    }
}
