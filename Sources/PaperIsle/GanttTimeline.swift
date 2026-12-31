import SwiftUI

/// Compute the same day-centred coordinates for each marker. Stagger nearby
/// symbols vertically, keeping the horizontal date stable at coarse scales.
struct GanttPlot {
    private typealias UI = GanttUI
    let window: GanttBlock?
    let plan: CGPoint?
    let due: CGPoint?
    let done: CGPoint?

    init(period: GanttPeriod, size: CGSize, planned: Date?, deadline: Date?, completed: Date?) {
        guard size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero else {
            window = nil
            plan = nil
            due = nil
            done = nil
            return
        }
        let block = GanttBlock(period: period, size: size, planned: planned, deadline: deadline)
        window = block
        let mid = size.height * UI.mid, lane = min(UI.markerLane, max(.zero, mid - UI.markerPad))
        let pad = min(UI.markerPad, size.width * UI.mid)
        func x(_ date: Date?) -> CGFloat? {
            guard let date, let position = period.position(of: date) else { return nil }
            return max(pad, min(size.width - pad, position * size.width))
        }
        func close(_ lhs: CGFloat?, _ rhs: CGFloat?) -> Bool {
            guard let lhs, let rhs else { return false }
            return abs(lhs - rhs) < UI.pointGap
        }
        let start = x(planned), end = x(deadline), finish = x(completed)
        plan = start.map { CGPoint(x: $0, y: mid - (close(start, end) ? lane : .zero)) }
        due = end.map { CGPoint(x: $0, y: mid) }
        // Actual completion has its own lane below the title, including
        // when the completion date precedes or follows the scheduled block.
        let dock = min(mid + UI.bar * UI.mid + UI.textGap, max(mid, size.height - UI.markerPad))
        let labelled = block != nil || (planned == nil && end != nil)
        done = finish.map { x in
            let overlap = close(start, x) || close(end, x)
            return CGPoint(x: x, y: labelled ? dock : mid + (overlap ? lane : .zero))
        }
    }
}

struct GanttTimeline: View {
    private typealias UI = GanttUI
    let period: GanttPeriod
    var line: GanttLine?
    var tone = GanttPalette.primary
    var movable = false
    var baseline: GanttBaselineMark? = nil
    var hiddenPredecessors = 0

    var body: some View {
        Canvas { context, size in
            guard size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero else { return }
            grid(&context, size)
            switch line {
            case .project(let project, _):
                if let block = GanttBlock(period: period, size: size, planned: project.summaryStart,
                                          deadline: project.summaryEnd, summary: true) {
                    context.fill(block.bracket, with: .color(tone))
                    if project.exceedsProjectDue {
                        let dot = CGRect(x: block.rect.maxX - 3, y: block.rect.minY - 3, width: 6, height: 6)
                        context.fill(Path(ellipseIn: dot), with: .color(PlanCalendarLayout.amber))
                    }
                }
                if let due = project.dueDate, let pos = period.position(of: due) {
                    let x = pos * size.width
                    let mid = size.height * UI.mid
                    var guide = Path()
                    guide.move(to: CGPoint(x: x, y: 4))
                    guide.addLine(to: CGPoint(x: x, y: size.height - 4))
                    context.stroke(guide, with: .color(Ink.primary.opacity(0.45)),
                                   style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    let color = project.exceedsProjectDue ? PlanCalendarLayout.amber : Ink.primary
                    context.draw(Text(Image(systemName: UI.dueSymbol)).font(.system(size: 11, weight: .bold))
                        .foregroundColor(color), at: CGPoint(x: x, y: mid))
                }
            case .task(let row, _):
                task(row, in: &context, size: size)
            case nil: break
            }
        }
        .accessibilityHidden(true)
    }

    private func grid(_ context: inout GraphicsContext, _ size: CGSize) {
        func fill(_ x: CGFloat, _ width: CGFloat, _ color: Color) {
            context.fill(Path(CGRect(x: x, y: .zero, width: width, height: size.height)), with: .color(color))
        }
        for day in period.dayBands where day.today || (day.weekend && period.zoom == .day) {
            let left = day.start * size.width, width = (day.end - day.start) * size.width
            if day.weekend && period.zoom == .day {
                fill(left, width, GanttPalette.weekend.opacity(UI.restOpacity))
            }
            if day.today {
                if period.zoom == .day { fill(left, width, GanttPalette.primary.opacity(UI.todayOpacity)) }
                if line != nil {
                    fill(left + (width - UI.dayLine) * UI.mid, UI.dayLine, GanttPalette.primary.opacity(UI.lineOpacity))
                }
            }
        }
        for tick in period.ticks {
            fill(tick.start * size.width, UI.tick, tick.start == .zero ? Ink.edge : Ink.edge.opacity(UI.gridOpacity))
        }
    }

    private func task(_ row: GanttProjection.Row, in context: inout GraphicsContext, size: CGSize) {
        let span = row.scheduleSpan
        let plot = GanttPlot(period: period, size: size, planned: span?.startDay ?? row.planned,
                             deadline: span?.estimatedEnd ?? row.effectiveDue, completed: row.item.completed)
        func symbol(_ name: String, at point: CGPoint, color: Color, fontSize: CGFloat = UI.marker) {
            context.draw(Text(Image(systemName: name)).font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(color), at: point)
        }
        func markBox(_ point: CGPoint) -> CGRect {
            CGRect(x: point.x - UI.markerPad, y: point.y - UI.markerPad,
                   width: UI.markerPad + UI.markerPad, height: UI.markerPad + UI.markerPad)
        }
        func dayX(_ date: Date?) -> CGFloat? {
            guard let date, let pos = period.position(of: date) else { return nil }
            let pad = min(UI.markerPad, size.width * UI.mid)
            return max(pad, min(size.width - pad, pos * size.width))
        }

        // Baseline overlay strip along the bottom edge of the row.
        if let baseline, let baseBlock = GanttBlock(period: period, size: size,
                                                    planned: baseline.startDay, deadline: baseline.endDay) {
            let bRect = CGRect(x: baseBlock.rect.minX, y: size.height - 7,
                               width: baseBlock.rect.width, height: 4)
            context.fill(Path(roundedRect: bRect, cornerRadius: 2),
                         with: .color(Ink.secondary.opacity(0.38)))
        }

        let mid = size.height * UI.mid
        let duePoint = dayX(row.effectiveDue).map { CGPoint(x: $0, y: mid) }

        if row.isMilestone, let mPoint = dayX(span?.startDay ?? row.planned ?? row.effectiveDue).map({ CGPoint(x: $0, y: mid) }) {
            // Milestone: large solid 14 pt diamond + right label, no duration bar.
            symbol(UI.dueSymbol, at: mPoint, color: tone, fontSize: 14)
            caption(row.item.title, target: markBox(mPoint), width: size.width, allowInside: false, in: &context)
        } else if row.conflict {
            if let start = dayX(row.planned).map({ CGPoint(x: $0, y: mid) }) {
                symbol(UI.planSymbol, at: start, color: PlanCalendarLayout.amber)
            }
            if let end = duePoint { symbol(UI.dueSymbol, at: end, color: PlanCalendarLayout.amber) }
        } else if let span, let block = GanttBlock(period: period, size: size, planned: span.startDay, deadline: span.estimatedEnd) {
            context.fill(block.path, with: .color(tone))

            // Draw diagonal amber-red overrun hatch beyond dueDay when estimatedEnd > dueDay.
            if row.effectiveOverrunsDue, let dueX = dayX(row.effectiveDueDay), dueX < block.rect.maxX {
                let overrunRect = CGRect(x: max(block.rect.minX, dueX), y: block.rect.minY,
                                         width: block.rect.maxX - max(block.rect.minX, dueX), height: block.rect.height)
                context.clipToLayer { layer in
                    layer.fill(block.path, with: .color(.white))
                }
                context.fill(Path(overrunRect), with: .color(PlanCalendarLayout.amber.opacity(0.45)))
                var hatch = Path()
                var x = overrunRect.minX - overrunRect.height
                while x < overrunRect.maxX {
                    hatch.move(to: CGPoint(x: x, y: overrunRect.maxY))
                    hatch.addLine(to: CGPoint(x: x + overrunRect.height, y: overrunRect.minY))
                    x += 6
                }
                context.stroke(hatch, with: .color(GanttDragUI.invalid.opacity(0.85)), lineWidth: 1.5)
            }

            // Draw dashed buffer line + due diamond when estimatedEnd < dueDay.
            if row.effectiveHasBuffer, let duePt = duePoint, duePt.x > block.rect.maxX + 2 {
                var dash = Path()
                dash.move(to: CGPoint(x: block.rect.maxX + 2, y: mid))
                dash.addLine(to: CGPoint(x: duePt.x - 6, y: mid))
                context.stroke(dash, with: .color(Ink.secondary.opacity(0.65)),
                               style: StrokeStyle(lineWidth: 1.25, dash: [4, 3]))
                symbol(UI.dueSymbol, at: duePt, color: row.overdue ? PlanCalendarLayout.amber : tone, fontSize: 10)
            } else if let duePt = duePoint {
                // Due diamond sits on or inside the bar end.
                let color = (row.effectiveOverrunsDue || row.overdue) ? GanttDragUI.invalid : Ink.sheet
                symbol(UI.dueSymbol, at: duePt, color: color, fontSize: 10)
            }

            // Subtle side grip indicators on movable bars.
            var gripWidth = CGFloat.zero
            if movable, row.canMove, period.zoom != .month {
                if !block.clippedStart && block.rect.width >= 26 {
                    let g = CGRect(x: block.rect.minX + 3, y: block.rect.midY - 5, width: 2, height: 10)
                    context.fill(Path(roundedRect: g, cornerRadius: 1), with: .color(GanttPalette.onBlock.opacity(0.75)))
                    gripWidth = 8
                }
                if !block.clippedEnd && block.rect.width >= 22 {
                    let g = CGRect(x: block.rect.maxX - 5, y: block.rect.midY - 5, width: 2, height: 10)
                    context.fill(Path(roundedRect: g, cornerRadius: 1), with: .color(GanttPalette.onBlock.opacity(0.75)))
                }
            }

            let singleDay = span.durationDays == 1
            if singleDay && block.rect.width >= UI.legendWidth && !span.hasBuffer && duePoint == nil {
                symbol(row.inherited ? UI.followsIcon : UI.daySymbol,
                       at: CGPoint(x: block.rect.midX, y: block.rect.midY), color: GanttPalette.onBlock)
            }

            // Label target extends past buffer/due diamond so caption doesn't collide with diamond.
            let labelRight = max(block.rect.maxX, duePoint.map { $0.x + 8 } ?? block.rect.maxX)
            let captionTarget = CGRect(x: block.rect.minX, y: block.rect.minY,
                                       width: singleDay ? (labelRight - block.rect.minX) : block.rect.width,
                                       height: block.rect.height)
            var titleText = row.item.title
            if let badge = baseline?.badgeText { titleText += " \(badge)" }
            if hiddenPredecessors > 0 { titleText = "←\(hiddenPredecessors) " + titleText }
            caption(titleText, target: captionTarget, width: size.width,
                    allowInside: !singleDay, grip: gripWidth, in: &context)
        } else if let end = duePoint {
            symbol(UI.dueSymbol, at: end, color: tone)
            caption(row.item.title, target: markBox(end), width: size.width, allowInside: false, in: &context)
        }
        if let finish = plot.done {
            if !row.conflict && span == nil && duePoint == nil {
                caption(row.item.title, target: markBox(finish), width: size.width, allowInside: false, in: &context)
            }
            context.fill(Path(ellipseIn: markBox(finish)), with: .color(Ink.sheet))
            symbol(UI.completionSymbol, at: finish, color: Ink.completion, fontSize: UI.finishMarker)
        }
    }

    private func caption(_ title: String, target: CGRect, width: CGFloat, allowInside: Bool, grip: CGFloat = .zero,
                         in context: inout GraphicsContext) {
        func measure(_ value: String) -> CGFloat {
            context.resolve(Text(verbatim: value).font(UI.blockLabel))
                .measure(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: UI.bar)).width
        }
        let length = measure(title)
        guard let slot = GanttCaption(target: target, width: width, textWidth: length, allowInside: allowInside,
                                      grip: grip)
        else { return }
        var label = title
        if length > slot.available {
            var low = Int.zero, high = title.count
            while low + 1 < high {
                let middle = low + (high - low) / 2
                let sample = String(title.prefix(middle)) + UI.ellipsis
                if measure(sample) <= slot.available { low = middle } else { high = middle }
            }
            guard low > .zero else { return }
            label = String(title.prefix(low)) + UI.ellipsis
        }
        let x: CGFloat, anchor: UnitPoint
        switch slot.position {
        case .inside: x = target.midX; anchor = .center
        case .after: x = target.maxX + UI.labelGap; anchor = .leading
        case .before: x = target.minX - UI.labelGap; anchor = .trailing
        }
        // Keep a grid line or the today guide from cutting through a label.
        if slot.position != .inside {
            let textWidth = length > slot.available ? measure(label) : length
            let origin = slot.position == .after ? x : x - textWidth
            let box = CGRect(x: origin, y: target.midY - UI.captionHeight * UI.mid,
                             width: textWidth, height: UI.captionHeight).insetBy(dx: -UI.textGap, dy: .zero)
            context.fill(Path(roundedRect: box, cornerRadius: UI.blockInset),
                         with: .color(Ink.sheet.opacity(UI.captionOpacity)))
        }
        let color = slot.position == .inside ? GanttPalette.onBlock : Ink.primary
        context.draw(Text(verbatim: label).font(UI.blockLabel).foregroundColor(color),
                     at: CGPoint(x: x, y: target.midY), anchor: anchor)
    }
}

struct GanttHeader: View {
    private typealias UI = GanttUI
    let period: GanttPeriod

    var body: some View {
        GeometryReader { proxy in
            let left = UI.labelWidth(proxy.size.width)
            let width = max(.zero, proxy.size.width - left)
            HStack(spacing: .zero) {
                HStack {
                    Text(UI.column)
                    Spacer()
                    Text(UI.progress).frame(width: UI.rollupWidth).help(UI.progressHint)
                }
                .font(.callout.weight(.medium)).foregroundStyle(Ink.secondary)
                .padding(.leading, UI.headerInset).padding(.trailing, UI.innerInset).frame(width: left)
                HStack(spacing: .zero) {
                    ForEach(period.ticks.indices, id: \.self) { index in
                        let tick = period.ticks[index]
                        let highlight = tick.today && period.zoom == .day
                        VStack(spacing: UI.textGap) {
                            Text(tick.label).font(.callout.weight(.semibold))
                                .frame(minWidth: UI.todayBadge, minHeight: UI.todayBadge)
                                .foregroundStyle(highlight ? GanttPalette.onBlock : (tick.today ? Ink.accent : Ink.primary))
                                .background(highlight ? GanttPalette.primary : .clear, in: Circle())
                            Text(tick.detail).font(.caption2).foregroundStyle(tick.today ? Ink.accent : Ink.secondary)
                        }
                        .monospacedDigit().lineLimit(1)
                        .frame(width: width * (tick.end - tick.start), height: UI.dateHeight)
                    }
                }.background(GanttTimeline(period: period))
            }
        }.frame(height: UI.dateHeight).background(Ink.chrome)
    }
}

struct GanttLegend: View {
    private typealias UI = GanttUI
    @Binding var colorByProject: Bool
    @Binding var showDependencies: Bool
    @Binding var showSequential: Bool
    @Binding var showWorkload: Bool
    let zoom: GanttZoom
    var undoVisibility: (() -> Void)?

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.compact) {
                RoundedRectangle(cornerRadius: UI.blockInset).fill(GanttPalette.primary)
                    .frame(width: UI.legendWidth, height: UI.marker)
                Text("工期条")
            }.help("从计划日按工期或预计时长绘制，未填工期为 1 天。")
            HStack(spacing: MistLayout.compact) {
                Rectangle().fill(Ink.secondary.opacity(0.65)).frame(width: 14, height: 1.5)
                Text("缓冲余量")
            }
            Label("截止/里程碑", systemImage: UI.dueSymbol)
            Label(UI.done, systemImage: UI.completionSymbol).foregroundStyle(Ink.completion)
            HStack(spacing: MistLayout.compact) {
                GanttPalette.primary.frame(width: UI.dayLine, height: UI.finishMarker)
                Text(UI.today)
            }
            Spacer()
            if let undoVisibility {
                Button(action: undoVisibility) {
                    Label(GanttVisibilityUI.undo, systemImage: GanttVisibilityUI.undoIcon)
                }
                .controlSize(.small).fixedSize().help(GanttVisibilityUI.undoHelp)
            }
            Toggle("依赖", isOn: $showDependencies).toggleStyle(.checkbox).controlSize(.small)
            if showDependencies {
                Toggle("顺序链", isOn: $showSequential).toggleStyle(.checkbox).controlSize(.small)
                    .help("显示或隐藏从 OmniFocus 顺序项目/任务组自动推导的依赖箭头")
            }
            Toggle("负荷图", isOn: $showWorkload).toggleStyle(.checkbox).controlSize(.small)
            Toggle(UI.colorChoice, isOn: $colorByProject).toggleStyle(.checkbox)
                .controlSize(.small).help(UI.colorHelp)
        }
        .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
        .padding(.horizontal, PlannerLayout.margin).frame(height: UI.legend)
    }
}
