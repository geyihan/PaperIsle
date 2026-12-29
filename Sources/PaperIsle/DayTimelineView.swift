import AppKit
import SwiftUI
import IsleCore

enum TimelineCalendarLabel {
    static let busy = "日历忙碌", displayOnly = "仅显示", summary = "日历日程"
    static let allDay = "全天日程", allDayDisplayOnly = allDay + PlanCalendarLayout.separator + displayOnly
}

extension PlannerListHierarchy {
    /// Clock positions and preview slots belong to the task, not its parent.
    /// Keep the task name first in narrow columns and the parent name in help.
    func timelineLabel(_ label: String, for id: UUID) -> String {
        guard let parent = parentTitle(of: id) else { return label }
        return label + PlanCalendarLayout.separator + PlanOutlineUI.parent + " " + parent
    }
}

struct TimelineTaskTitle: View {
    let item: PlanItem
    let hierarchy: PlannerListHierarchy

    var body: some View {
        HStack(spacing: MistLayout.compact) {
            if hierarchy.parentTitle(of: item.id) != nil {
                Image(systemName: PlanOutlineUI.childSymbol)
                    .font(.caption2).foregroundStyle(Ink.secondary).accessibilityHidden(true)
            }
            Text(verbatim: hierarchy.timelineLabel(item.title, for: item.id))
        }
    }
}

extension DayTimelineBlock {
    /// The projection owns execution evidence and precise synced times.
    /// Only split reservations have a separate clock for each grid block.
    func reservationPhase(_ phase: PlanExecution.Phase?, at now: Date) -> PlanExecution.Phase? {
        guard let phase, phase.hasReservationLabel, let part else { return phase }
        guard let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount,
              let segment = parts.first(where: { $0.id == part.id }),
              segment.uses(PlanPolicy.calendar.timeZone), let interval = try? segment.interval()
        else { return .unscheduled }
        return phase.inReservation(interval, now: now)
    }
}

/// Keep the original duration or clock readable even in narrow, overlapping blocks.
struct TimelineReservationLabel: View {
    let text: String
    let phase: PlanExecution.Phase?

    var body: some View {
        if let phase, phase.hasReservationLabel {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: text + PlanCalendarLayout.separator + phase.label).fixedSize()
                Text(verbatim: text)
            }
        } else {
            Text(verbatim: text)
        }
    }
}

struct DayTimelineTimeProposal: Identifiable, Equatable, Sendable {
    let id = UUID()
    let item: PlanItem
    let targetDay: Date
    let targetClock: PlanClock?
    let targetEstimatedMinutes: Int?
    let version: UUID
    var checkedLags: GanttLagArchive.Snapshot? = nil
    var partID: UUID? = nil
    var partMinutes: Int? = nil
    var shownPartConflicts: PlanPartsEditorConflicts? = nil
    let partZone = TimeZone.current
}

struct DayTimelineView: View {
    private typealias Layout = PlanCalendarLayout
    let date: Date
    let today: Date
    let snapshot: DayTimelineSnapshot
    let allItems: [PlanItem]
    let carryoverItems: [PlanItem]
    let urgentItems: [PlanItem]
    let catalog: OmniCatalog?
    let settings: PlanCapacitySettings
    let dragAccess: GanttMove.Access
    let storeGeneration: UUID
    let edit: (PlanItem) -> Void
    let toggle: (PlanItem) -> Void
    let createAt: (Date, PlanClock?) -> Void
    let commitBlock: (DayTimelineTimeProposal) -> Void
    var showBacklog: Bool
    var fixedNow: Date?
    var meetingWorkspace: Workspace? = nil
    var keyboardFocus: UUID? = nil
    var completion: OmniCompletionAccess = .disabled
    var runningIDs: Set<UUID> = []
    var executionPhases: [UUID: PlanExecution.Phase] = [:]
    var hierarchy: PlannerListHierarchy = .empty
    var togglePin: ((PlanItem, UUID?, UUID) -> Void)? = nil
    var suggestBlock: ((DayTimelineTimeProposal) -> Void)? = nil
    @UIState private var meetingWindow: MeetingWindow?
    private enum Marker {
        static let gutter: CGFloat = 49
        static let untimedPreview = 4
        static let pillTitleWidth: CGFloat = 160
        static let conflict = "与日历日程重叠"
        static let compactHeight: CGFloat = 28
        static let minimumLabelHeight: CGFloat = 12
        static let multilineHeight: CGFloat = 48
        static let multilineCount = 2
        static let blockInset: CGFloat = 8
    }

    @AppStorage("PaperIsle.day.timelineZoom") private var zoomRaw: Double = 60
    @UIState private var untimedExpanded = false
    @UIState private var dragSession = UUID()
    @UIState private var movingID: DayTimelineBlock.GridID?
    @UIState private var movePreviewMinute: Int?
    @UIState private var resizingID: DayTimelineBlock.GridID?
    @UIState private var resizePreviewMinutes: Int?
    @UIState private var dropHoverMinute: Int?
    @UIState private var activeDraggedItem: PlanItem?

    private var zoom: DayTimelineZoom {
        DayTimelineZoom(rawValue: zoomRaw) ?? .normal
    }
    private var hourHeight: CGFloat { zoom.hourHeight }
    private var calendar: Calendar { PlanPolicy.calendar }
    private var isToday: Bool { calendar.isDate(date, inSameDayAs: today) }
    private var totalHeight: CGFloat { hourHeight * 24 }
    private var untimedLimit: Int? { untimedExpanded ? nil : Marker.untimedPreview }

    var body: some View {
        let data = snapshot
        let timedFocus = keyboardFocus.flatMap { data.firstGridID(for: $0) }
        let frame = RoundedRectangle(cornerRadius: Layout.frameRadius, style: .continuous)
        HStack(spacing: .zero) {
            if showBacklog {
                leftRail(data)
                Rectangle().fill(Ink.edge).frame(width: MistLayout.separator)
            }
            VStack(spacing: .zero) {
                timelineTopBar(data)
                if !data.untimedItems.isEmpty || !data.allDayMeetings.isEmpty {
                    untimedBand(data)
                    Divider()
                }
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        ZStack(alignment: .topLeading) {
                            hourGrid
                            workdayShading
                            meetingLayer(data)
                            blockLayer(data)
                            TimelineNowIndicator(day: date, hourHeight: hourHeight, leading: Marker.gutter, fixedDate: fixedNow)
                            if let dropMinute = dropHoverMinute {
                                dropPreview(minute: dropMinute)
                            }
                            VStack(spacing: .zero) {
                                Color.clear
                                    .frame(height: DayTimelineLayout.y(
                                        forMinute: DayTimelineLayout.initialScrollMinute(
                                            for: data, isToday: isToday, now: today, settings: settings, calendar: calendar
                                        ),
                                        hourHeight: hourHeight
                                    ))
                                Color.clear
                                    .frame(height: 1)
                                    .id("timeline-initial-anchor")
                            }
                            .allowsHitTesting(false)
                        }
                        .frame(height: totalHeight)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { location in
                            let minute = DayTimelineLayout.snappedMinute(forY: location.y, hourHeight: hourHeight)
                            createAt(date, PlanClock(hour: minute / 60, minute: minute % 60))
                        }
                        .dropDestination(for: PlanDragPayload.self) { payloads, location in
                            dropHoverMinute = nil
                            activeDraggedItem = nil
                            guard let payload = payloads.first, payload.partID == nil, payload.storeGeneration == storeGeneration,
                                  let item = allItems.first(where: { $0.id == payload.taskID }),
                                  item.scheduleParts == nil, dragAccess.canSchedule(item) else { return false }
                            let minute = DayTimelineLayout.snappedMinute(forY: location.y, hourHeight: hourHeight)
                            let clock = PlanClock(hour: minute / 60, minute: minute % 60)
                            commitBlock(DayTimelineTimeProposal(
                                item: item, targetDay: date, targetClock: clock,
                                targetEstimatedMinutes: nil, version: storeGeneration
                            ))
                            return true
                        } isTargeted: { targeted in
                            if !targeted { dropHoverMinute = nil }
                        }
                    }
                    .task(id: date) {
                        await Task.yield()
                        guard !Task.isCancelled, timedFocus == nil else { return }
                        proxy.scrollTo("timeline-initial-anchor", anchor: .top)
                    }
                    .task(id: timedFocus) {
                        guard let timedFocus else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(timedFocus, anchor: .center)
                    }
                    .onChange(of: date) { _, _ in
                        cancelGestures()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Ink.sheet)
        .clipShape(frame)
        .overlay { frame.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        .preference(key: TimelineVisibleTasks.self, value: TimelineVisibleTasks.ids(data, limit: untimedLimit))
        .sheet(item: $meetingWindow) { window in
            if let meetingWorkspace { MeetingPanel(model: meetingWorkspace, window: window).paperTint() }
        }
        .onChange(of: date) { _, _ in meetingWindow = nil }
        .onChange(of: meetingWorkspace != nil) { _, _ in meetingWindow = nil }
        .onChange(of: storeGeneration) { _, _ in
            cancelGestures()
            dragSession = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            cancelGestures()
        }
        .onKeyPress(.escape) {
            guard movingID != nil || resizingID != nil else { return .ignored }
            cancelGestures()
            return .handled
        }
    }

    private func cancelGestures() {
        movingID = nil
        movePreviewMinute = nil
        resizingID = nil
        resizePreviewMinutes = nil
        dropHoverMinute = nil
        activeDraggedItem = nil
    }

    private func timelineTopBar(_ data: DayTimelineSnapshot) -> some View {
        HStack(spacing: MistLayout.gap) {
            Text("时间轴 · \(data.timedBlocks.count) 个时间块")
                .font(.caption.weight(.medium))
                .foregroundStyle(Ink.secondary)
            Spacer(minLength: .zero)
            if meetingWorkspace != nil && (!data.meetingBlocks.isEmpty || !data.allDayMeetings.isEmpty) {
                Button(MeetingUI.button) { meetingWindow = MeetingWindow(date: date, minute: nil) }
            } else {
                Text("双击空白时段新建").font(.caption2).foregroundStyle(Ink.secondary)
            }
            Picker("缩放", selection: $zoomRaw) {
                ForEach(DayTimelineZoom.allCases) { mode in
                    Text(mode.label).tag(Double(mode.rawValue))
                }
            }
            .navigationSegments().fixedSize()
        }
        .padding(.horizontal, Layout.columnInset)
        .frame(height: PlannerLayout.stripHeight)
        .background(Ink.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.edge).frame(height: MistLayout.separator) }
    }

    private func leftRail(_ data: DayTimelineSnapshot) -> some View {
        VStack(spacing: .zero) {
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    railSection("今日未定时", items: data.untimedItems, empty: "拖回这里可清除时刻")
                        .dropDestination(for: PlanDragPayload.self) { payloads, _ in
                            guard let payload = payloads.first, payload.partID == nil, payload.storeGeneration == storeGeneration,
                                  let item = allItems.first(where: { $0.id == payload.taskID }),
                                  item.scheduleParts == nil, item.plannedClock != nil,
                                  dragAccess.canSchedule(item) else { return false }
                            commitBlock(DayTimelineTimeProposal(
                                item: item, targetDay: date, targetClock: nil,
                                targetEstimatedMinutes: nil, version: storeGeneration
                            ))
                            return true
                        }
                    if !urgentItems.isEmpty {
                        railSection("临近截止 / 旗标", items: urgentItems, empty: nil)
                    }
                    if !carryoverItems.isEmpty {
                        railSection("昨日未完", items: carryoverItems, empty: nil)
                    }
                }
                .padding(Layout.columnInset)
            }
            Divider()
            Button { createAt(date, nil) } label: {
                Label("新建今日任务", systemImage: "plus")
                    .font(.callout)
                    .foregroundStyle(Ink.accent)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 266)
        .background(Ink.paper)
    }

    @ViewBuilder
    private func railSection(_ title: String, items: [PlanItem], empty: String?) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                Text("(\(items.count))").font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
            }
            if items.isEmpty, let empty {
                Text(empty).font(.caption).foregroundStyle(Ink.secondary).padding(.vertical, 4)
            } else {
                PlannerTaskRows(items, hierarchy: hierarchy, item: \.self, reveal: keyboardFocus) { item in
                    railCard(item)
                }
            }
        }
    }

    @ViewBuilder
    private func railCard(_ item: PlanItem) -> some View {
        let est = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
        let draggable = item.scheduleParts == nil && dragAccess.canSchedule(item)
        let row = HStack(spacing: MistLayout.gap) {
            statusButton(item)
            Button { edit(item) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: MistLayout.compact) {
                        Text(est.map(PlanTimeModel.formatMinutes) ?? "未估时")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(est != nil ? Ink.accent : Ink.secondary)
                        if let due = item.due {
                            Text("· \(due.formatted(Desktop.dateFormat))截止")
                                .font(.caption2).foregroundStyle(PlanDeadline.hasPassed(item, at: today) ? Layout.amber : Ink.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlLayout.radius)
                .strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false)
        }
        .contextMenu { PlanCalendarSyncButton(item: item) }

        if draggable {
            row.draggable(PlanDragPayload(
                sessionID: dragSession, storeGeneration: storeGeneration,
                taskID: item.id, fromBacklog: true
            )) {
                activeDraggedItem = item
                return Text(verbatim: item.title)
                    .font(.callout)
                    .padding(.horizontal, MistLayout.interval)
                    .padding(.vertical, MistLayout.compact)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        } else {
            row
        }
    }

    private func statusButton(_ item: PlanItem) -> some View {
        let mark = PlanCalendarMark(item: item, today: today, completion: completion,
                                    running: runningIDs.contains(item.id), phase: executionPhases[item.id])
        return PlanTaskStatusButton(mark: mark, edit: { edit(item) }, toggle: { toggle(item) })
    }

    private func untimedBand(_ data: DayTimelineSnapshot) -> some View {
        let visibleItems = data.untimedItems.prefix(untimedLimit ?? data.untimedItems.count)
        let untimedFocus = keyboardFocus.flatMap { id in visibleItems.contains { $0.id == id } ? id : nil }
        return VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack(spacing: MistLayout.gap) {
                Text("全天 / 未定时刻").font(.caption2.weight(.medium)).foregroundStyle(Ink.secondary)
                if data.untimedItems.count > Marker.untimedPreview {
                    Button(untimedExpanded ? "收起" : "展开全部 \(data.untimedItems.count) 项") {
                        untimedExpanded.toggle()
                    }
                    .buttonStyle(.plain).font(.caption2).foregroundStyle(Ink.accent)
                }
                Spacer()
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MistLayout.gap) {
                        ForEach(data.allDayMeetings.indices, id: \.self) { idx in
                            Text(data.allDayMeetings[idx].displayOnly ? TimelineCalendarLabel.allDayDisplayOnly : TimelineCalendarLabel.allDay)
                                .font(.caption).foregroundStyle(Ink.secondary)
                                .padding(.horizontal, MistLayout.gap).padding(.vertical, 3)
                                .background(data.allDayMeetings[idx].color?.color.opacity(GanttDragUI.tint) ?? GanttPalette.weekend, in: Capsule())
                        }
                        ForEach(visibleItems) { item in
                            untimedPill(item)
                                .timelineFocus(item, selected: keyboardFocus)
                                .id(item.id)
                        }
                    }
                }
                .task(id: untimedFocus) {
                    guard let untimedFocus else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(untimedFocus, anchor: .center)
                }
            }
        }
        .padding(.horizontal, Layout.columnInset)
        .padding(.vertical, MistLayout.gap)
        .background(Ink.paper)
    }

    @ViewBuilder
    private func untimedPill(_ item: PlanItem) -> some View {
        let mark = PlanCalendarMark(item: item, today: today, completion: completion, running: runningIDs.contains(item.id))
        let pill = Button { edit(item) } label: {
            HStack(spacing: 4) {
                Image(systemName: mark.glyph)
                    .font(.caption2)
                    .foregroundStyle(mark.symbolTone)
                    .accessibilityHidden(true)
                TimelineTaskTitle(item: item, hierarchy: hierarchy)
                    .font(.caption).lineLimit(Layout.secondaryLines).frame(maxWidth: Marker.pillTitleWidth, alignment: .leading)
            }
            .padding(.horizontal, MistLayout.gap).padding(.vertical, 3)
            .background(Ink.sheet, in: Capsule())
            .overlay { Capsule().strokeBorder(Ink.edge, lineWidth: MistLayout.separator) }
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(mark.stateLabel))
        .help(hierarchy.timelineLabel(item.title, for: item.id) + Layout.separator + mark.stateLabel)
        .contextMenu {
            Button("查看详情") { edit(item) }
            PlanCalendarSyncButton(item: item)
        }
        if item.scheduleParts == nil && dragAccess.canSchedule(item) {
            pill.draggable(PlanDragPayload(
                sessionID: dragSession, storeGeneration: storeGeneration,
                taskID: item.id, fromBacklog: true
            ))
        } else {
            pill
        }
    }

    private var workdayShading: some View {
        let startY = DayTimelineLayout.y(forMinute: settings.workdayStart.totalMinutes, hourHeight: hourHeight)
        let endY = DayTimelineLayout.y(forMinute: settings.workdayEnd.totalMinutes, hourHeight: hourHeight)
        return VStack(spacing: .zero) {
            GanttPalette.weekend.opacity(0.45).frame(height: startY)
            Color.clear.frame(height: max(0, endY - startY))
            GanttPalette.weekend.opacity(0.45).frame(height: max(0, totalHeight - endY))
        }
        .padding(.leading, 52)
        .allowsHitTesting(false)
    }

    private var hourGrid: some View {
        Canvas { context, size in
            let gutter: CGFloat = 52
            for hour in 0...24 {
                let y = CGFloat(hour) * hourHeight
                var line = Path()
                line.move(to: CGPoint(x: gutter, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(Ink.edge.opacity(0.65)), lineWidth: 0.5)
                if hour < 24 {
                    let label = Text(String(format: "%02d:00", hour))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(Ink.secondary)
                    context.draw(label, at: CGPoint(x: gutter - 8, y: y + 7), anchor: .trailing)
                    let halfY = y + hourHeight * 0.5
                    var half = Path()
                    half.move(to: CGPoint(x: gutter, y: halfY))
                    half.addLine(to: CGPoint(x: size.width, y: halfY))
                    context.stroke(half, with: .color(Ink.edge.opacity(0.28)),
                                   style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                }
            }
            var divider = Path()
            divider.move(to: CGPoint(x: gutter, y: 0))
            divider.addLine(to: CGPoint(x: gutter, y: size.height))
            context.stroke(divider, with: .color(Ink.edge), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }

    private func meetingLayer(_ data: DayTimelineSnapshot) -> some View {
        GeometryReader { geo in
            let gutter: CGFloat = 56
            let width = max(40, geo.size.width - gutter - 10)
            ForEach(data.meetingBlocks) { block in
                let y = DayTimelineLayout.y(forMinute: block.startMinute, hourHeight: hourHeight)
                let h = DayTimelineLayout.height(forDuration: block.durationMinutes, hourHeight: hourHeight)
                let card = HStack(spacing: 4) {
                    Rectangle().fill(block.color?.color ?? Ink.secondary).frame(width: 3)
                    Text(block.displayOnly ? TimelineCalendarLabel.displayOnly : TimelineCalendarLabel.busy)
                        .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Text("只读日历").font(.caption2).foregroundStyle(Ink.secondary.opacity(0.8))
                }
                .padding(.trailing, 6)
                .frame(width: width, height: h, alignment: .topLeading)
                .background(block.color?.color.opacity(GanttDragUI.tint) ?? GanttPalette.weekend.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                // Partial calendars still consume time, but cannot open meeting details.
                if meetingWorkspace != nil {
                    card.onTapGesture { meetingWindow = MeetingWindow(date: date, minute: block.startMinute) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { meetingWindow = MeetingWindow(date: date, minute: block.startMinute) }
                        .offset(x: gutter, y: y)
                } else {
                    card.allowsHitTesting(false).offset(x: gutter, y: y)
                }
            }
        }
    }

    private func blockLayer(_ data: DayTimelineSnapshot) -> some View {
        GeometryReader { geo in
            let gutter: CGFloat = 56
            let usable = max(60, geo.size.width - gutter - 10)
            ForEach(data.timedBlocks, id: \.gridID) { block in
                let isMoving = movingID == block.gridID
                let isResizing = resizingID == block.gridID
                let startMin = isMoving ? (movePreviewMinute ?? block.startMinute) : block.startMinute
                let durMin = isResizing ? (resizePreviewMinutes ?? block.durationMinutes) : block.durationMinutes
                let colWidth = usable / CGFloat(block.columnCount)
                let x = gutter + CGFloat(block.column) * colWidth
                let y = DayTimelineLayout.y(forMinute: startMin, hourHeight: hourHeight)
                let h = DayTimelineLayout.blockHeight(for: block, hourHeight: hourHeight, preview: durMin)
                timelineCard(block, startMinute: startMin, durationMinutes: durMin, width: max(48, colWidth - 4), height: h)
                    .offset(x: x, y: y)
            }
        }
    }

    private func timelineCard(
        _ block: DayTimelineBlock,
        startMinute: Int,
        durationMinutes: Int,
        width: CGFloat,
        height: CGFloat
    ) -> some View {
        let item = block.item
        let phase = block.reservationPhase(executionPhases[item.id], at: fixedNow ?? today)
        let mark = PlanCalendarMark(item: item, today: today, completion: completion,
                                    running: runningIDs.contains(item.id), phase: phase)
        let canEdit = dragAccess.canSchedule(item)
        let compact = height < Marker.compactHeight
        let previewing = movingID == block.gridID || resizingID == block.gridID
        let overlap = previewing ? snapshot.overlapMinutes(excluding: block.gridID, start: startMinute,
            minutes: durationMinutes, calendarVisible: true, settings: settings) : Int.zero
        let highlight = previewing ? overlap > .zero : block.overlapsVisibleTask || !block.overlappingMeetings.isEmpty
        let borderColor: Color = block.exceedsDue ? .red : (highlight ? Layout.amber : Ink.accent)
        let startText = PlanClock(hour: startMinute / 60, minute: startMinute % 60).label
        let endMin = min(PlanClock.minutesPerDay, startMinute + durationMinutes)
        let endText = endMin >= PlanClock.minutesPerDay ? "24:00" : String(format: "%02d:%02d", endMin / 60, endMin % 60)

        return ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                if height >= Marker.minimumLabelHeight || block.part == nil {
                    blockHeader(block, height: height,
                                range: overlap > .zero ? GridPartLabel.warning(overlap) : "\(startText)–\(endText)")
                }
                if height >= 42 {
                    HStack(spacing: MistLayout.gap) {
                        TimelineReservationLabel(text: PlanTimeModel.formatMinutes(durationMinutes),
                                                 phase: previewing ? nil : phase)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Ink.accent)
                        if !block.isEstimated {
                            Text("默认块 · 拖底边可调").font(.caption2).foregroundStyle(Ink.secondary)
                        }
                        if item.key != nil {
                            Image(systemName: "doc.text").font(.caption2).foregroundStyle(Ink.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, Marker.blockInset)
            .padding(.top, compact ? .zero : MistLayout.verticalInset)
            .padding(.bottom, compact ? .zero : Marker.blockInset)
            .frame(width: width, height: height, alignment: .topLeading)
            .clipped()
            .background(Ink.selected.opacity(item.status == .done ? 0.35 : 0.65),
                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(borderColor.opacity(0.75),
                                  style: block.isEstimated ? StrokeStyle(lineWidth: 1) : StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            .overlay(alignment: .leading) {
                if highlight {
                    Rectangle().fill(Layout.amber).frame(width: 3)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                }
            }
            .opacity(block.availability.isAvailable || item.status == .done ? 1.0 : 0.55)
            .contentShape(Rectangle())
            .onTapGesture { edit(item) }
            .contextMenu {
                Button("查看详情") { edit(item) }
                if block.showsCalendarAction { PlanCalendarSyncButton(item: item) }
                if canEdit {
                    GridPartMenu(block: block, day: date, version: storeGeneration, togglePin: togglePin,
                                 suggest: suggestBlock)
                }
                if canEdit && block.part == nil {
                    Button("清除时刻（仅留计划日）") {
                        commitBlock(DayTimelineTimeProposal(
                            item: item, targetDay: date, targetClock: nil,
                            targetEstimatedMinutes: nil, version: storeGeneration
                        ))
                    }
                }
            }
            .help(blockTooltip(block, stateLabel: mark.stateLabel))
            .modifier(TimelineBlockControls(
                block: block, stateLabel: hierarchy.timelineLabel(mark.stateLabel, for: item.id),
                day: date, version: storeGeneration, editable: canEdit && block.part == nil, edit: edit, commit: commitBlock
            ))
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { value in
                        guard canEdit else { return }
                        movingID = block.gridID
                        let baseY = DayTimelineLayout.y(forMinute: block.startMinute, hourHeight: hourHeight)
                        movePreviewMinute = DayTimelineLayout.snappedMinute(forY: baseY + value.translation.height,
                                                                            hourHeight: hourHeight)
                    }
                    .onEnded { value in
                        guard canEdit, movingID == block.gridID else { cancelGestures(); return }
                        let baseY = DayTimelineLayout.y(forMinute: block.startMinute, hourHeight: hourHeight)
                        let nextMin = DayTimelineLayout.snappedMinute(forY: baseY + value.translation.height,
                                                                      hourHeight: hourHeight)
                        cancelGestures()
                        guard nextMin != block.startMinute else { return }
                        let clock = PlanClock(hour: nextMin / PlanClock.minutesPerHour,
                                              minute: nextMin % PlanClock.minutesPerHour)
                        commitBlock(block.proposal(day: date, version: storeGeneration, start: clock))
                    }
            )

            if canEdit, block.part != nil,
               DayTimelineLayout.blockHeight(for: block, hourHeight: hourHeight) >= GridPartLabel.minimumHeight {
                GridPartResizeHandle(block: block, width: width, hourHeight: hourHeight, preview: { minutes in
                    resizingID = block.gridID
                    resizePreviewMinutes = minutes
                }, commit: { minutes in
                    guard resizingID == block.gridID else { cancelGestures(); return }
                    cancelGestures()
                    guard minutes != block.durationMinutes else { return }
                    commitBlock(block.proposal(day: date, version: storeGeneration, duration: minutes))
                })
            } else if canEdit, block.part == nil {
                // Ordinary blocks keep their existing estimate editing behavior.
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: width, height: 8)
                    .overlay {
                        Capsule().fill(Ink.secondary.opacity(0.45)).frame(width: 28, height: 3)
                    }
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                resizingID = block.gridID
                                resizePreviewMinutes = DayTimelineLayout.snappedDuration(
                                    deltaY: value.translation.height,
                                    initialMinutes: block.durationMinutes,
                                    startMinute: block.startMinute,
                                    hourHeight: hourHeight
                                )
                            }
                            .onEnded { value in
                                guard resizingID == block.gridID else { cancelGestures(); return }
                                let nextDur = DayTimelineLayout.snappedDuration(
                                    deltaY: value.translation.height,
                                    initialMinutes: block.durationMinutes,
                                    startMinute: block.startMinute,
                                    hourHeight: hourHeight
                                )
                                cancelGestures()
                                guard nextDur != block.durationMinutes || !block.isEstimated else { return }
                                commitBlock(DayTimelineTimeProposal(
                                    item: item, targetDay: date,
                                    targetClock: block.startClock,
                                    targetEstimatedMinutes: nextDur, version: storeGeneration
                                ))
                            }
                    )
            }
        }
        .timelineFocus(item, selected: keyboardFocus)
        .id(block.gridID)
    }

    private func blockHeader(_ block: DayTimelineBlock, height: CGFloat, range: String) -> some View {
        let item = block.item
        return HStack(spacing: Layout.secondaryInset) {
            if block.pinnedOnGrid {
                Image(systemName: GridPartLabel.lock).font(.caption2).accessibilityLabel(GridPartLabel.pinned)
            }
            if let part = block.part {
                // The whole task owns completion. Opening a segment should never
                // give the impression that only this reservation can be completed.
                Text(verbatim: part.counter)
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(Ink.accent)
            } else {
                statusButton(item)
            }
            TimelineTaskTitle(item: item, hierarchy: hierarchy)
                .font(height < Marker.compactHeight ? .caption2 : .callout.weight(.medium))
                .foregroundStyle(item.status == .done ? Ink.secondary : Ink.primary)
                .strikethrough(item.status == .done)
                .lineLimit(height >= Marker.multilineHeight ? Marker.multilineCount : Layout.secondaryLines)
            Spacer(minLength: .zero)
            Text(verbatim: range).font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
        }
    }

    private func blockTooltip(_ block: DayTimelineBlock, stateLabel: String) -> String {
        var parts = [hierarchy.timelineLabel(block.item.title, for: block.item.id), stateLabel,
                     block.timeRangeLabel, PlanTimeModel.formatMinutes(block.durationMinutes)]
        if block.pinnedOnGrid { parts.append(GridPartLabel.pinned) }
        if block.overlapsVisibleTask { parts.append(GridPartLabel.overlap) }
        if let part = block.part { parts.append(part.label) }
        if block.exceedsDue { parts.append("超过截止时刻") }
        if !block.overlappingMeetings.isEmpty {
            parts.append(Marker.conflict)
        }
        return parts.joined(separator: Layout.separator)
    }

    private func dropPreview(minute: Int) -> some View {
        let dur = activeDraggedItem.flatMap { PlanTimeModel.effectiveEstimatedMinutes(for: $0, catalog: catalog) }
            ?? settings.defaultBlockMinutes
        let y = DayTimelineLayout.y(forMinute: minute, hourHeight: hourHeight)
        let h = DayTimelineLayout.height(forDuration: dur, hourHeight: hourHeight)
        let label = "\(PlanClock(hour: minute / 60, minute: minute % 60).label) · \(PlanTimeModel.formatMinutes(dur))"
        return RoundedRectangle(cornerRadius: ControlLayout.radius)
            .fill(Ink.accent.opacity(0.18))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(Ink.accent, lineWidth: 1.5)
            }
            .overlay(alignment: .topLeading) {
                Text(label).font(.caption.bold().monospacedDigit()).foregroundStyle(Ink.accent).padding(4)
            }
            .frame(height: h)
            .padding(.leading, 56).padding(.trailing, 10)
            .offset(y: y)
            .allowsHitTesting(false)
    }
}
