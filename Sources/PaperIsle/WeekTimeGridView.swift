import SwiftUI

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
    let focus: (PlanItem) -> Void
    let createAt: (Date, PlanClock?) -> Void
    let commitBlock: (DayTimelineTimeProposal) -> Void

    var fixedNow: Date?

    @AppStorage("PaperIsle.week.fiveDayMode") private var fiveDayPreferred = false
    @UIState private var untimedExpanded = false
    @UIState private var dragSession = UUID()
    @UIState private var movingTarget: (id: UUID, day: Date, minute: Int)?

    private let hourHeight: CGFloat = 52
    private let gutterWidth: CGFloat = 46
    private var totalHeight: CGFloat { hourHeight * 24 }
    private var calendar: Calendar { PlanPolicy.calendar }
    private var narrow: Bool { availableWidth < 960 }
    private var displayedDays: [PlanDay] {
        (narrow && fiveDayPreferred) ? Array(days.prefix(5)) : days
    }

    var body: some View {
        let visibleDays = displayedDays
        let frame = RoundedRectangle(cornerRadius: Layout.frameRadius, style: .continuous)

        VStack(spacing: .zero) {
            gridHeader(visibleDays)
            Divider()
            untimedStrip(visibleDays, snapshots: snapshots)
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: .zero) {
                        timeRuler
                        ForEach(visibleDays, id: \.date) { day in
                            let snap = snapshots[day.date]
                            dayColumn(day: day, snapshot: snap)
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
                    proxy.scrollTo("week-grid-start", anchor: .top)
                }
            }
        }
        .background(Ink.sheet)
        .clipShape(frame)
        .overlay { frame.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        .onChange(of: storeGeneration) { _, _ in
            movingTarget = nil
            dragSession = UUID()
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

    private func untimedStrip(_ visibleDays: [PlanDay], snapshots: [Date: DayTimelineSnapshot]) -> some View {
        let maxCount = visibleDays.map { snapshots[$0.date]?.untimedItems.count ?? 0 }.max() ?? 0
        let limit = untimedExpanded ? maxCount : 3
        return HStack(alignment: .top, spacing: .zero) {
            VStack(spacing: 2) {
                Text("全天").font(.caption2).foregroundStyle(Ink.secondary)
                if maxCount > 3 {
                    Button(untimedExpanded ? "收起" : "+\(maxCount - 3)") { untimedExpanded.toggle() }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(Ink.accent)
                }
            }
            .frame(width: gutterWidth)
            .padding(.top, 4)

            ForEach(visibleDays, id: \.date) { day in
                let items = snapshots[day.date]?.untimedItems ?? []
                let shown = Array(items.prefix(limit))
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(shown) { item in
                        let chip = Button { edit(item) } label: {
                            Text(verbatim: item.title)
                                .font(.caption2)
                                .lineLimit(1)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: 4))
                                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Ink.edge, lineWidth: 0.5) }
                        }
                        .buttonStyle(.plain)
                        if dragAccess.canSchedule(item) {
                            chip.draggable(PlanDragPayload(
                                sessionID: dragSession, storeGeneration: storeGeneration,
                                taskID: item.id, fromBacklog: true
                            ))
                        } else {
                            chip
                        }
                    }
                    if !untimedExpanded && items.count > 3 {
                        Text("+\(items.count - 3) 项").font(.caption2).foregroundStyle(Ink.secondary)
                    }
                }
                .padding(4)
                .frame(minWidth: .zero, maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                .overlay(alignment: .leading) { Rectangle().fill(Ink.edge).frame(width: MistLayout.separator) }
            }
        }
        .background(Ink.paper)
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

    private func dayColumn(day: PlanDay, snapshot: DayTimelineSnapshot?) -> some View {
        let startY = DayTimelineLayout.y(forMinute: settings.workdayStart.totalMinutes, hourHeight: hourHeight)
        let endY = DayTimelineLayout.y(forMinute: settings.workdayEnd.totalMinutes, hourHeight: hourHeight)
        return GeometryReader { geo in
            let colW = geo.size.width
            ZStack(alignment: .topLeading) {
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

                if let snapshot {
                    ForEach(snapshot.meetingBlocks) { m in
                        let y = DayTimelineLayout.y(forMinute: m.startMinute, hourHeight: hourHeight)
                        let h = DayTimelineLayout.height(forDuration: m.durationMinutes, hourHeight: hourHeight)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(m.color?.color.opacity(GanttDragUI.tint) ?? GanttPalette.weekend.opacity(0.85))
                            .overlay(alignment: .topLeading) {
                                Text(verbatim: m.title).font(.caption2).foregroundStyle(Ink.secondary)
                                    .lineLimit(1).padding(3)
                            }
                            .frame(width: max(12, colW - 4), height: h)
                            .offset(x: 2, y: y)
                            .allowsHitTesting(false)
                    }

                    ForEach(snapshot.timedBlocks) { block in
                        let isMoving = movingTarget?.id == block.id && calendar.isDate(movingTarget!.day, inSameDayAs: day.date)
                        let startMin = isMoving ? movingTarget!.minute : block.startMinute
                        let slotW = max(20, (colW - 4) / CGFloat(block.columnCount))
                        let x = 2 + CGFloat(block.column) * slotW
                        let y = DayTimelineLayout.y(forMinute: startMin, hourHeight: hourHeight)
                        let h = DayTimelineLayout.height(forDuration: block.durationMinutes, hourHeight: hourHeight)
                        gridBlock(block, day: day.date, width: max(16, slotW - 2), height: h)
                            .offset(x: x, y: y)
                    }
                }
                TimelineNowIndicator(day: day.date, hourHeight: hourHeight, fixedDate: fixedNow)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { location in
                let minute = DayTimelineLayout.snappedMinute(forY: location.y, hourHeight: hourHeight)
                createAt(day.date, PlanClock(hour: minute / 60, minute: minute % 60))
            }
            .dropDestination(for: PlanDragPayload.self) { payloads, location in
                guard let payload = payloads.first, payload.storeGeneration == storeGeneration,
                      let item = allItems.first(where: { $0.id == payload.taskID }),
                      dragAccess.canSchedule(item) else { return false }
                let minute = DayTimelineLayout.snappedMinute(forY: location.y, hourHeight: hourHeight)
                let clock = PlanClock(hour: minute / 60, minute: minute % 60)
                commitBlock(DayTimelineTimeProposal(
                    item: item, targetDay: day.date, targetClock: clock,
                    targetEstimatedMinutes: nil, version: storeGeneration
                ))
                return true
            }
        }
    }

    @ViewBuilder
    private func gridBlock(_ block: DayTimelineBlock, day: Date, width: CGFloat, height: CGFloat) -> some View {
        let item = block.item
        let canEdit = dragAccess.canSchedule(item)
        let card = VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: item.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(item.status == .done ? Ink.secondary : Ink.primary)
                .strikethrough(item.status == .done)
                .lineLimit(height >= 36 ? 2 : 1)
            if height >= 28 {
                Text(block.startClock.label)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Ink.secondary)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(width: width, height: height, alignment: .topLeading)
        .background(Ink.selected.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(block.exceedsDue ? Color.red : Ink.accent.opacity(0.7), lineWidth: 1)
        }
        .opacity(block.availability.isAvailable || item.status == .done ? 1.0 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { edit(item) }
        .contextMenu {
            Button("查看详情") { edit(item) }
            if item.status != .done { Button("进入专注") { focus(item) } }
            if canEdit {
                Button("清除时刻") {
                    commitBlock(DayTimelineTimeProposal(
                        item: item, targetDay: day, targetClock: nil,
                        targetEstimatedMinutes: nil, version: storeGeneration
                    ))
                }
            }
        }
        .help("\(item.title) · \(block.timeRangeLabel)")
        .modifier(TimelineBlockControls(block: block, day: day, version: storeGeneration, editable: canEdit,
                                        edit: edit, commit: commitBlock))

        if canEdit {
            card.draggable(PlanDragPayload(
                sessionID: dragSession, storeGeneration: storeGeneration,
                taskID: item.id, fromBacklog: false
            ))
        } else {
            card
        }
    }
}
