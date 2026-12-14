import SwiftUI

/// Compute the same day-centred coordinates for each marker. Stagger nearby
/// symbols vertically, keeping the horizontal date stable at coarse scales.
struct GanttPlot {
    private typealias UI = GanttUI
    let window: Range<Double>?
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
        if let planned, let deadline { window = period.span(from: planned, to: deadline) }
        else { window = nil }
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
        done = finish.map { CGPoint(x: $0, y: mid + (close(start, finish) || close(end, finish) ? lane : .zero)) }
    }
}

extension GanttProjection.Row {
    var ganttTone: Color {
        if conflict || overdue { return PlanCalendarLayout.amber }
        switch item.status {
        case .done: return Ink.completion
        case .doing: return PlanCalendarLayout.running
        case .todo, .cancelled: return Ink.accent
        }
    }
}

struct GanttTimeline: View {
    private typealias UI = GanttUI
    let period: GanttPeriod
    var line: GanttLine?

    var body: some View {
        Canvas { context, size in
            guard size.width > .zero, size.height > .zero else { return }
            func fill(_ rect: CGRect, _ tone: Color) { context.fill(Path(rect), with: .color(tone)) }
            func band(_ span: Range<Double>, _ height: CGFloat, _ tone: Color) {
                let rect = CGRect(x: span.lowerBound * size.width, y: (size.height - height) * UI.mid,
                                  width: (span.upperBound - span.lowerBound) * size.width, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: UI.radius), with: .color(tone))
            }
            func mark(_ point: CGPoint?, symbol: String, tone: Color, width: CGFloat = UI.marker) {
                guard let point else { return }
                context.draw(Text(Image(systemName: symbol)).font(.system(size: width)).foregroundColor(tone), at: point)
            }
            for day in period.dayBands where day.today || day.weekend {
                let rect = CGRect(x: day.start * size.width, y: .zero,
                                  width: (day.end - day.start) * size.width, height: size.height)
                fill(rect, day.today ? Ink.accent.opacity(UI.todayOpacity) : Ink.wash.opacity(UI.restOpacity))
                if day.today && line != nil {
                    fill(CGRect(x: rect.midX - UI.dayLine * UI.mid, y: .zero, width: UI.dayLine, height: size.height),
                         Ink.accent.opacity(UI.lineOpacity))
                }
            }
            for tick in period.ticks {
                fill(CGRect(x: tick.start * size.width, y: .zero, width: UI.tick, height: size.height), Ink.edge)
            }
            switch line {
            case .project(let project, _):
                if let first = project.summaryStart, let last = project.summaryEnd,
                   let span = period.span(from: first, to: last) {
                    band(span, UI.projectBar, Ink.secondary)
                }
            case .task(let row, _):
                let plot = GanttPlot(period: period, size: size, planned: row.planned,
                                     deadline: row.item.due, completed: row.item.completed)
                let tone = row.ganttTone
                if let span = plot.window, !row.conflict { band(span, UI.bar, tone.opacity(UI.bandOpacity)) }
                if row.inherited, let p = plot.plan {
                    let radius = UI.marker * UI.mid
                    let ring = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: UI.marker, height: UI.marker))
                    context.fill(ring, with: .color(Ink.sheet))
                    context.stroke(ring, with: .color(tone), lineWidth: UI.markerStroke)
                } else {
                    mark(plot.plan, symbol: UI.planSymbol, tone: tone)
                }
                mark(plot.due, symbol: UI.dueSymbol, tone: tone)
                mark(plot.done, symbol: UI.completionSymbol, tone: Ink.completion, width: UI.finishMarker)
            case nil: break
            }
        }
        .accessibilityHidden(true)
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
                        VStack(spacing: UI.textGap) {
                            Text(tick.label).font(.callout.weight(.semibold))
                            Text(tick.detail).font(.caption2)
                        }
                        .monospacedDigit().lineLimit(1)
                        .foregroundStyle(tick.today ? Ink.accent : (tick.weekend ? Ink.secondary : Ink.primary))
                        .frame(width: width * (tick.end - tick.start), height: UI.dateHeight)
                    }
                }.background(GanttTimeline(period: period))
            }
        }.frame(height: UI.dateHeight).background(Ink.chrome)
    }
}

struct GanttLegend: View {
    private typealias UI = GanttUI

    var body: some View {
        HStack(spacing: PlannerLayout.gap) {
            Label(UI.window, systemImage: UI.windowSymbol).foregroundStyle(Ink.accent)
            Label(UI.plan, systemImage: UI.planSymbol)
            Label(UI.follows, systemImage: UI.followSymbol)
            Label(UI.due, systemImage: UI.dueSymbol)
            Label(UI.done, systemImage: UI.completionSymbol).foregroundStyle(Ink.completion)
            Label(UI.overdue, systemImage: UI.alert).foregroundStyle(PlanCalendarLayout.amber)
            Spacer()
            HStack(spacing: MistLayout.compact) {
                Ink.wash.frame(width: UI.marker, height: UI.marker)
                Text(UI.weekend)
                Ink.accent.frame(width: UI.dayLine, height: UI.finishMarker)
                Text(UI.today)
            }
        }
        .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
        .padding(.horizontal, PlannerLayout.margin).frame(height: UI.legend)
    }
}
