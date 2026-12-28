import SwiftUI

enum GanttWorkloadModel {
    struct DayLoad: Equatable, Sendable, Identifiable {
        var id: Date { date }
        let date: Date
        let minutes: Int
        let unestimatedCount: Int
        let count: Int
        let availableMinutes: Int
        let dailyCountLimit: Int
        let coveringTaskIDs: Set<UUID>

        func isOverloaded(mode: PlanCapacitySettings.Mode) -> Bool {
            switch mode {
            case .hours: return minutes > availableMinutes || (availableMinutes == .zero && count > .zero)
            case .count: return count > dailyCountLimit
            }
        }
    }

    /// Aggregate ONLY visible, non-hidden open leaf tasks present in `listing.lines`.
    /// Explicit reservations take precedence over the duration-based estimate.
    static func compute(
        listing: GanttListing,
        catalog: OmniCatalog?,
        settings: PlanCapacitySettings,
        busy: [CalendarBusySpan] = [],
        calendar: Calendar = PlanPolicy.calendar
    ) -> [DayLoad] {
        var visibleLeaves = [GanttProjection.Row]()
        for line in listing.lines {
            if case .task(let row, _) = line,
               !row.hasChildren,
               !row.inherited,
               !row.item.missing,
               row.item.status == .todo || row.item.status == .doing {
                visibleLeaves.append(row)
            }
        }

        let dates = listing.period.dayBands.enumerated().compactMap { offset, _ in
            calendar.date(byAdding: .day, value: offset, to: listing.period.interval.start)
                .map { calendar.startOfDay(for: $0) }
        }
        let daySet = Set(dates)
        var partMinutes = [UUID: [Date: Int]]()
        for row in visibleLeaves {
            if let parts = row.item.scheduleParts {
                partMinutes[row.id] = DayCapacityEngine.partMinutes(parts, days: daySet, calendar: calendar)
            }
        }

        return dates.map { day in
            let budget = DayCapacityBudget(day: day, settings: settings, busy: busy, calendar: calendar)
            var minutes = Int.zero
            var unestimated = Int.zero
            var covering = Set<UUID>()

            for row in visibleLeaves {
                if let reservations = partMinutes[row.id] {
                    if let reserved = reservations[day], covering.insert(row.id).inserted { minutes += reserved }
                    continue
                }
                guard let span = row.scheduleSpan, !span.conflict, span.covers(day: day, calendar: calendar),
                      covering.insert(row.id).inserted else { continue }
                if let est = PlanTimeModel.effectiveEstimatedMinutes(for: row.item, catalog: catalog) {
                    minutes += max(1, Int((Double(est) / Double(max(1, span.durationDays))).rounded()))
                } else {
                    unestimated += 1
                }
            }
            return DayLoad(
                date: day, minutes: minutes, unestimatedCount: unestimated,
                count: covering.count, availableMinutes: budget.availableMinutes,
                dailyCountLimit: budget.dailyCountLimit, coveringTaskIDs: covering
            )
        }
    }
}

/// Bottom 76 pt pixel-aligned workload histogram synchronized with `GanttHeader` and `GanttTable`.
struct GanttWorkloadStrip: View {
    private typealias UI = GanttUI
    let listing: GanttListing
    let loads: [GanttWorkloadModel.DayLoad]
    @Binding var mode: PlanCapacitySettings.Mode
    @Binding var selectedDay: Date?
    let settings: PlanCapacitySettings

    static let height: CGFloat = 76

    private var overloadedCount: Int {
        loads.filter { $0.isOverloaded(mode: mode) }.count
    }

    var body: some View {
        GeometryReader { proxy in
            let left = UI.labelWidth(proxy.size.width)
            let rightWidth = max(.zero, proxy.size.width - left)
            HStack(spacing: .zero) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode == .hours
                         ? "每日负荷 · 上限 \(PlanTimeModel.formatHours(settings.dailyWorkMinutes))"
                         : "每日负荷 · 上限 \(settings.dailyCountLimit) 项")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(overloadedCount > 0 ? "本时段超限 \(overloadedCount) 天" : "本时段负荷均衡")
                        .font(.caption2)
                        .foregroundStyle(overloadedCount > 0 ? PlanCalendarLayout.amber : Ink.secondary)
                    Picker("口径", selection: $mode) {
                        ForEach(PlanCapacitySettings.Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .navigationSegments().fixedSize()
                }
                .padding(.horizontal, UI.headerInset)
                .frame(width: left, height: Self.height, alignment: .leading)
                .background(Ink.chrome)

                Rectangle().fill(Ink.edge).frame(width: UI.tick)

                if listing.period.zoom == .month {
                    monthSummary(width: rightWidth)
                } else {
                    dayBars(width: rightWidth)
                }
            }
        }
        .frame(height: Self.height)
        .background(Ink.sheet)
    }

    private func monthSummary(width: CGFloat) -> some View {
        let totalMin = loads.reduce(0) { $0 + $1.minutes }
        let peakDay = loads.max { (mode == .hours ? $0.minutes : $0.count) < (mode == .hours ? $1.minutes : $1.count) }
        return HStack(spacing: PlannerLayout.gap) {
            Text("月刻度负荷摘要：总估时 \(PlanTimeModel.formatHours(totalMin))")
                .font(.callout).foregroundStyle(Ink.primary)
            if let peakDay, peakDay.count > 0 {
                Text("峰值日 \(peakDay.date.formatted(Desktop.dateFormat))（\(mode == .hours ? PlanTimeModel.formatHours(peakDay.minutes) : "\(peakDay.count) 项")）")
                    .font(.callout).foregroundStyle(peakDay.isOverloaded(mode: mode) ? PlanCalendarLayout.amber : Ink.secondary)
            }
            Spacer()
            Text("切换日/周刻度可逐日点选高亮").font(.caption).foregroundStyle(Ink.secondary)
        }
        .padding(.horizontal, PlannerLayout.margin)
        .frame(width: width, height: Self.height)
    }

    private func dayBars(width: CGFloat) -> some View {
        let limitValue = mode == .hours ? max(1, settings.dailyWorkMinutes) : max(1, settings.dailyCountLimit)
        let peak = max(limitValue, loads.map { mode == .hours ? $0.minutes : $0.count }.max() ?? 1)
        let chartH: CGFloat = 46
        let limitY = chartH * (1.0 - CGFloat(limitValue) / CGFloat(peak))

        return ZStack(alignment: .topLeading) {
            // Dashed limit reference line
            Path { path in
                let y = 10 + limitY
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: width, y: y))
            }
            .stroke(Ink.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .allowsHitTesting(false)

            ForEach(Array(zip(listing.period.dayBands.indices, listing.period.dayBands)), id: \.0) { index, band in
                if loads.indices.contains(index) {
                    let load = loads[index]
                    let metric = mode == .hours ? load.minutes : load.count
                    let barH = metric > 0 ? max(3, chartH * CGFloat(metric) / CGFloat(peak)) : 0
                    let x = band.start * width
                    let w = max(2, (band.end - band.start) * width)
                    let over = load.isOverloaded(mode: mode)
                    let selected = selectedDay.map { PlanPolicy.calendar.isDate($0, inSameDayAs: load.date) } ?? false

                    Button {
                        if selected { selectedDay = nil } else { selectedDay = load.date }
                    } label: {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            if barH > 0 {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(over ? PlanCalendarLayout.amber : (selected ? Ink.accent : GanttPalette.primary.opacity(0.75)))
                                    .frame(width: max(2, min(18, w - 4)), height: barH)
                            }
                            if listing.period.zoom == .day {
                                Text("\(PlanPolicy.calendar.component(.day, from: load.date))")
                                    .font(.system(size: 9).monospacedDigit())
                                    .foregroundStyle(selected ? Ink.accent : Ink.secondary)
                                    .frame(height: 16)
                            } else {
                                Color.clear.frame(height: 10)
                            }
                        }
                        .frame(width: w, height: Self.height - 4)
                        .background(selected ? Ink.selected.opacity(0.5) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .offset(x: x, y: 2)
                    .help(dayTooltip(load))
                    .accessibilityLabel(over ? "当天负荷，已超限" : "当天负荷")
                    .accessibilityValue(Text(dayTooltip(load)))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .frame(width: width, height: Self.height)
    }

    private func dayTooltip(_ load: GanttWorkloadModel.DayLoad) -> String {
        let d = load.date.formatted(Desktop.dateFormat)
        let metric = mode == .hours
            ? "已排 \(PlanTimeModel.formatHours(load.minutes)) (+\(load.unestimatedCount)未估时) / 可用 \(PlanTimeModel.formatHours(load.availableMinutes))"
            : "已排 \(load.count) / 上限 \(load.dailyCountLimit) 项"
        return "\(d) · \(metric) · 点击高亮当天任务"
    }
}
