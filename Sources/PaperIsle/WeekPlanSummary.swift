import SwiftUI

/// The source is PlanProjection.rows, not the outline or the visible-only
/// list. Each independent assignment contributes once to the selected week.
enum WeekPlanBreakdown: String, Identifiable {
    case running = "进行中", waiting = "没开始", extra = "超额完成"

    var id: Self { self }
    func matches(_ item: PlanItem) -> Bool {
        guard !item.missing else { return false }
        switch self {
        case .running: return !item.extra && item.status == .doing
        case .waiting: return !item.extra && item.status == .todo
        case .extra: return item.extra && item.status == .done
        }
    }
}

struct WeekPlanSummary: View {
    let stats: PlanStats
    let rows: [PlanItem]
    let start: Date
    let edit: (PlanItem) -> Void

    private typealias Style = WeekPlanStyle
    private enum Layout {
        static let height: CGFloat = 112, inset: CGFloat = 16, narrowInset: CGFloat = 10
        static let wide: CGFloat = 1000
        static let mainShare = 0.266, middleShare = 0.177
        static let titleSize: CGFloat = 12, mainSize: CGFloat = 31, middleSize: CGFloat = 21
        static let titleHeight: CGFloat = 18, mainHeight: CGFloat = 39, middleHeight: CGFloat = 29
        static let legendHeight: CGFloat = 22, top: CGFloat = 12, legendGap: CGFloat = 12
        static let trackInset: CGFloat = 3, minimumScale = 0.78
        static let unit = "项", times = "次", punctual = "按时完成", delayed = "延期"
        static let rate = "本周完成率", noPlan = "暂无计划内任务", noFinish = "暂无已完成计划"
        static let noDelays = "这周没有延期", prompt = "完成的都按时"
        static let extraHint = "计划外完成单独统计", rateHelp = "计划内已完成项数除以计划内总项数，超额完成单列。"
        static let delayHelp = "只统计从原有排期改到更晚日期的次数。"
        static let star = "star.fill", arrow = "chevron.right"
        static let detailWidth: CGFloat = 304, detailHeight: CGFloat = 280, detailGap: CGFloat = 10
    }
    @UIState private var showing: WeekPlanBreakdown?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Style.radius, style: .continuous)
        GeometryReader { proxy in
            let width = proxy.size.width
            let inset = width >= Layout.wide ? Layout.inset : Layout.narrowInset
            HStack(alignment: .top, spacing: .zero) {
                planned
                    .padding(.horizontal, inset)
                    .frame(width: width * Layout.mainShare, alignment: .leading)
                metric(Layout.punctual, value: stats.onTime, note: timingNote)
                    .padding(.horizontal, inset)
                    .frame(width: width * Layout.middleShare, alignment: .leading)
                    .weekDivider()
                metric(Layout.delayed, value: stats.delayed, unit: Layout.times, note: delayNote)
                    .padding(.horizontal, inset)
                    .frame(width: width * Layout.middleShare, alignment: .leading)
                    .help(Layout.delayHelp + "共改期 \(stats.postponed) 次。")
                    .weekDivider()
                Button { showing = .extra } label: {
                    metric(WeekPlanBreakdown.extra.rawValue, value: stats.extras, note: extraNote, extra: true)
                        .padding(.horizontal, inset)
                        .frame(width: width * Layout.middleShare, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).weekDivider()
                .help(Layout.extraHint)
                .accessibilityLabel("查看超额完成的 \(stats.extras) 项")
                .popover(isPresented: presented(.extra)) { detail(.extra) }
                rate
                    .padding(.horizontal, inset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .weekDivider()
            }
            .frame(height: Layout.height)
        }
        .frame(height: Layout.height)
        .background(Ink.sheet, in: shape)
        .overlay { shape.strokeBorder(Style.divider, lineWidth: Style.hairline).allowsHitTesting(false) }
        .font(.system(size: Style.caption))
        .foregroundStyle(Style.secondary)
        .monospacedDigit()
        .onChange(of: start) { _, _ in showing = nil }
    }

    private var planned: some View {
        let week = PlanPolicy.calendar.component(.weekOfYear, from: start)
        let title = "第 \(week) 周完成"
        return VStack(alignment: .leading, spacing: .zero) {
            heading(title)
            HStack(alignment: .firstTextBaseline, spacing: Style.gap) {
                number(stats.total > .zero ? String(stats.finished) : PlanCalendarLayout.valueMissing)
                if stats.total > .zero {
                    Text("/ \(stats.total) 项").font(.body)
                }
            }
            .frame(height: Layout.mainHeight)
            .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
            .accessibilityElement(children: .combine)
            WeekPlanTrack(fraction: stats.fraction).padding(.vertical, Layout.trackInset)
            HStack(spacing: Layout.legendGap) {
                status(.running, count: stats.running, color: Style.running)
                status(.waiting, count: stats.waiting, color: Style.waiting)
            }
            .frame(height: Layout.legendHeight)
        }
        .padding(.top, Layout.top)
        .frame(maxHeight: .infinity, alignment: .top)
        .help("计划内完成 \(stats.finished) / \(stats.total) 项，取消 \(stats.cancelled) 项，来源未找到 \(stats.missing) 项。")
    }

    private func status(_ key: WeekPlanBreakdown, count: Int, color: Color) -> some View {
        Button { showing = key } label: {
            legend("\(key.rawValue) \(count)", color: color)
                .frame(height: Layout.legendHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查看计划内\(key.rawValue)的 \(count) 项")
        .popover(isPresented: presented(key)) { detail(key) }
    }

    private func legend(_ text: String, color: Color) -> some View {
        HStack(spacing: MistLayout.compact) {
            Circle().fill(color).frame(width: Style.dot, height: Style.dot).accessibilityHidden(true)
            Text(text).lineLimit(1).minimumScaleFactor(Layout.minimumScale)
        }
    }

    private var rate: some View {
        VStack(alignment: .leading, spacing: .zero) {
            heading(Layout.rate)
            number(stats.rate).frame(height: Layout.mainHeight)
            if stats.total > .zero {
                legend("计划 \(stats.rate)", color: Style.done).frame(height: Layout.legendHeight)
            } else {
                Text(Layout.noPlan).frame(height: Layout.legendHeight)
            }
            WeekPlanTrack(fraction: stats.fraction, background: Style.divider,
                          height: Style.rateTrack)
                .padding(.top, Layout.trackInset)
        }
        .padding(.top, Layout.top)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
        .help(Layout.rateHelp)
    }

    private func number(_ text: String) -> some View {
        Text(text).font(.system(size: Layout.mainSize, weight: .medium))
            .foregroundStyle(Ink.primary).lineLimit(1).minimumScaleFactor(Layout.minimumScale)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: Layout.titleSize)).lineLimit(1)
            .frame(height: Layout.titleHeight)
    }

    private func metric(_ title: String, value: Int, unit: String = Layout.unit, note: String,
                        extra: Bool = false) -> some View {
        let tint = extra ? Style.amber : Style.secondary
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: Style.gap) {
                if extra { Image(systemName: Layout.star).font(.caption2).foregroundStyle(Style.star) }
                heading(title).foregroundStyle(tint)
                if extra {
                    Spacer(minLength: .zero)
                    Image(systemName: Layout.arrow).font(.caption2).foregroundStyle(Style.star)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.compact) {
                Text(String(value)).font(.system(size: Layout.middleSize)).foregroundStyle(Ink.primary)
                Text(unit).font(.callout)
            }
            .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
            .frame(height: Layout.middleHeight)
            Text(note).foregroundStyle(tint)
                .lineLimit(2).minimumScaleFactor(Layout.minimumScale)
                .multilineTextAlignment(.leading).padding(.top, Layout.trackInset)
        }
        .padding(.top, Layout.top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private var timingNote: String {
        if stats.finished == .zero { return Layout.noFinish }
        if stats.unknownTime > .zero { return "晚完成 \(stats.late) 项，时间未知 \(stats.unknownTime) 项" }
        return stats.late == .zero ? Layout.prompt : "晚完成 \(stats.late) 项"
    }

    private var delayNote: String {
        stats.postponed == .zero ? Layout.noDelays : "共改期 \(stats.postponed) 次"
    }

    private var extraNote: String {
        stats.unplanned == .zero ? Layout.extraHint : "共 \(stats.unplanned) 项计划外任务"
    }

    private func presented(_ key: WeekPlanBreakdown) -> Binding<Bool> {
        Binding(get: { showing == key }, set: { visible in
            if visible { showing = key } else if showing == key { showing = nil }
        })
    }

    private func detail(_ key: WeekPlanBreakdown) -> some View {
        let items = rows.filter(key.matches)
        return VStack(alignment: .leading, spacing: Layout.detailGap) {
            Text("\(key.rawValue) · \(items.count) 项").font(.headline)
            if items.isEmpty {
                Text("所选范围暂无此类任务。").font(.callout).foregroundStyle(Ink.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Layout.detailGap) {
                        ForEach(items) { item in
                            Button {
                                showing = nil
                                edit(item)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: Style.gap) {
                                    if let day = item.planned {
                                        Text(PlanCalendarLayout.weekday(day)).foregroundStyle(Ink.secondary)
                                    }
                                    Text(verbatim: item.title).lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer(minLength: .zero)
                                    Image(systemName: Layout.arrow).font(.caption).foregroundStyle(Ink.secondary)
                                }
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(item.title)
                        }
                    }
                }.frame(maxHeight: Layout.detailHeight)
            }
        }
        .padding(Layout.inset).frame(width: Layout.detailWidth)
        .font(.body).foregroundStyle(Ink.primary)
    }
}

private extension View {
    func weekDivider() -> some View {
        overlay(alignment: .leading) {
            Rectangle().fill(WeekPlanStyle.divider).frame(width: WeekPlanStyle.hairline).allowsHitTesting(false)
        }
    }
}
