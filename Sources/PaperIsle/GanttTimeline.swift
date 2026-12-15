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

    var body: some View {
        Canvas { context, size in
            guard size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero else { return }
            grid(&context, size)
            switch line {
            case .project(let project, _):
                if let block = GanttBlock(period: period, size: size, planned: project.summaryStart,
                                          deadline: project.summaryEnd, summary: true) {
                    context.fill(block.bracket, with: .color(tone))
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
        let plot = GanttPlot(period: period, size: size, planned: row.planned,
                             deadline: row.item.due, completed: row.item.completed)
        func symbol(_ name: String, at point: CGPoint, color: Color, fontSize: CGFloat = UI.marker) {
            context.draw(Text(Image(systemName: name)).font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(color), at: point)
        }
        func markBox(_ point: CGPoint) -> CGRect {
            CGRect(x: point.x - UI.markerPad, y: point.y - UI.markerPad,
                   width: UI.markerPad + UI.markerPad, height: UI.markerPad + UI.markerPad)
        }

        // No dots at either end of an ordinary span. Its edges already show
        // both dates. Single dates and conflicts retain their own semantics.
        if row.conflict {
            if let start = plot.plan { symbol(UI.planSymbol, at: start, color: PlanCalendarLayout.amber) }
            if let end = plot.due { symbol(UI.dueSymbol, at: end, color: PlanCalendarLayout.amber) }
        } else if let block = plot.window {
            context.fill(block.path, with: .color(tone))
            var gripWidth = CGFloat.zero
            if movable, row.canMove, let planned = row.item.planned,
               let handle = GanttDragHandle(period: period, size: size, block: block, planned: planned,
                                            deadline: row.item.due), !handle.single {
                handle.draw(in: &context)
                gripWidth = handle.rect.width
            }
            let dateOnly = row.item.due == nil
            if dateOnly && block.rect.width >= UI.legendWidth {
                symbol(row.inherited ? UI.followsIcon : UI.daySymbol,
                       at: CGPoint(x: block.rect.midX, y: block.rect.midY), color: GanttPalette.onBlock)
            }
            caption(row.item.title, target: block.rect, width: size.width, allowInside: !dateOnly,
                    grip: gripWidth, in: &context)
        } else if let end = plot.due {
            symbol(UI.dueSymbol, at: end, color: tone)
            caption(row.item.title, target: markBox(end), width: size.width, allowInside: false, in: &context)
        }
        if let finish = plot.done {
            if !row.conflict && plot.window == nil && plot.due == nil {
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
    let zoom: GanttZoom
    var undoVisibility: (() -> Void)?

    var body: some View {
        HStack(spacing: PlannerLayout.gap) {
            HStack(spacing: MistLayout.compact) {
                RoundedRectangle(cornerRadius: UI.blockInset).fill(GanttPalette.primary)
                    .frame(width: UI.legendWidth, height: UI.marker)
                Text(UI.window)
            }.help(UI.windowHelp)
            Label(UI.follows, systemImage: UI.followsIcon)
            Label(UI.dueOnly, systemImage: UI.dueSymbol)
            Label(UI.done, systemImage: UI.completionSymbol).foregroundStyle(Ink.completion)
            HStack(spacing: MistLayout.compact) {
                GanttPalette.primary.frame(width: UI.dayLine, height: UI.finishMarker)
                Text(UI.today)
            }
            if zoom == .day {
                HStack(spacing: MistLayout.compact) {
                    GanttPalette.weekend.frame(width: UI.marker, height: UI.marker)
                    Text(UI.weekend)
                }
            }
            Spacer()
            if let undoVisibility {
                Button(action: undoVisibility) {
                    Label(GanttVisibilityUI.undo, systemImage: GanttVisibilityUI.undoIcon)
                }
                .controlSize(.small).fixedSize().help(GanttVisibilityUI.undoHelp)
            }
            Toggle(UI.colorChoice, isOn: $colorByProject).toggleStyle(.checkbox)
                .controlSize(.small).help(UI.colorHelp)
        }
        .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
        .padding(.horizontal, PlannerLayout.margin).frame(height: UI.legend)
    }
}
