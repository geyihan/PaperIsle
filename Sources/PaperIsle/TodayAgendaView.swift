import SwiftUI

struct TodayAgendaView: View {
    private enum UI {
        static let clockWidth: CGFloat = 42, node: CGFloat = 7, stroke: CGFloat = 1
        static let minHeight: CGFloat = 42, nowHeight: CGFloat = 26
        static let lines = 2, single = 1
        static let elapsed = 0.60, normal = 1.0
        static let meeting = "日历占用", present = "现在"
        static let existing = "安排已有任务", add = "新建本地任务", locate = "在左侧清单中定位"
        static let plus = "plus", list = "text.badge.plus", calendar = "calendar"
        static let endOfDay = "24:00"
        static func free(_ interval: DateInterval) -> String {
            let minutes = Int(interval.duration / GanttSlotPlan.secondsPerMinute)
            return "空闲 " + PlanTimeModel.formatMinutes(minutes)
        }
        static func end(_ interval: DateInterval) -> String {
            PlanPolicy.calendar.isDate(interval.start, inSameDayAs: interval.end)
                ? interval.end.formatted(OmniTodayUI.time) : endOfDay
        }
    }
    let blocks: [TodayAgenda.Block]
    let meetings: [DateInterval]
    let windows: [DateInterval]
    let now: Date
    let focused: TodayAgenda.Focus?
    let locate: (UUID) -> Void
    let create: (DateInterval) -> Void
    let arrange: (DateInterval) -> Void
    let drop: ([PlanDragPayload], DateInterval) -> Bool
    @UIState private var target: DateInterval?

    var body: some View {
        let lines = TodayAgenda.lines(blocks: blocks, meetings: meetings, windows: windows, now: now)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: .zero) {
                    ForEach(lines) { line in
                        row(line).id(line.id)
                    }
                }
                .padding(.horizontal, MistLayout.interval)
            }
            .task {
                await Task.yield()
                guard !Task.isCancelled else { return }
                let anchor = focused?.destination.flatMap { requested in
                    lines.contains { $0.id == requested } ? requested : nil
                }
                proxy.scrollTo(anchor ?? TodayAgenda.Anchor.now, anchor: .center)
            }
            .onChange(of: focused) { _, focus in
                guard let anchor = focus?.destination, lines.contains(where: { $0.id == anchor }) else { return }
                proxy.scrollTo(anchor, anchor: .center)
            }
        }
    }

    private func row(_ line: TodayAgenda.Line) -> some View {
        let span = line.interval
        let current = line.id == .now
        let past = span.end <= now && !current
        let tint = current ? Ink.accent : (past ? Ink.secondary : Ink.primary)
        return HStack(spacing: MistLayout.gap) {
            VStack(alignment: .trailing, spacing: MistLayout.compact) {
                Text(span.start.formatted(OmniTodayUI.time))
                    .fontWeight(current ? .bold : .medium).foregroundStyle(tint)
                if span.duration > .zero { Text(UI.end(span)).font(.caption).foregroundStyle(Ink.secondary) }
            }
            .font(.callout.monospacedDigit()).lineLimit(UI.single).minimumScaleFactor(UI.elapsed)
            .frame(width: UI.clockWidth, alignment: .trailing)
            ZStack {
                Rectangle().fill(Ink.edge).frame(width: UI.stroke)
                Circle().fill(current ? Ink.accent : Ink.secondary)
                    .frame(width: UI.node, height: UI.node)
            }.frame(width: UI.node)
            tile(line)
                .frame(maxWidth: .infinity, minHeight: current ? UI.nowHeight : UI.minHeight, alignment: .leading)
                .padding(.vertical, MistLayout.verticalInset)
        }
        .opacity(past ? UI.elapsed : UI.normal)
    }

    @ViewBuilder private func tile(_ line: TodayAgenda.Line) -> some View {
        switch line {
        case .now:
            HStack {
                Text(UI.present).font(.caption.weight(.bold)).fixedSize()
                Rectangle().frame(height: UI.stroke)
            }.foregroundStyle(Ink.accent)
        case .meeting:
            Label(UI.meeting, systemImage: UI.calendar).font(.callout).foregroundStyle(Ink.secondary)
                .padding(.horizontal, MistLayout.gap)
        case .task(let block):
            Button { locate(block.taskID) } label: {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(verbatim: block.title).lineLimit(UI.lines).font(.callout.weight(.medium))
                        .foregroundStyle(Ink.primary)
                    if !block.detail.isEmpty {
                        Text(verbatim: block.detail).font(.caption).foregroundStyle(Ink.secondary)
                            .lineLimit(UI.single).truncationMode(.middle)
                    }
                }
                .multilineTextAlignment(.leading).padding(MistLayout.gap)
                .frame(maxWidth: .infinity, minHeight: UI.minHeight, alignment: .leading)
                .background(focused?.taskID == block.taskID ? Ink.selected : Ink.sheet,
                            in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).help([UI.locate, block.title, block.detail].filter { !$0.isEmpty }
                .joined(separator: OmniTodayUI.separator))
        case .opening(let span):
            HStack(spacing: MistLayout.gap) {
                Button { create(span) } label: {
                    Label(UI.free(span), systemImage: UI.plus)
                        .font(.callout.weight(.medium)).lineLimit(UI.single)
                        .frame(maxWidth: .infinity, minHeight: UI.minHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help(UI.add)
                IconButton(UI.list, UI.existing) { arrange(span) }
            }
            .padding(.horizontal, MistLayout.gap).foregroundStyle(Ink.accent)
            .background(target == span ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay(RoundedRectangle(cornerRadius: ControlLayout.radius)
                .stroke(target == span ? Ink.accent : Color.clear, lineWidth: UI.stroke).allowsHitTesting(false))
            .dropDestination(for: PlanDragPayload.self) { payload, _ in
                drop(payload, span)
            } isTargeted: { over in
                if over { target = span } else if target == span { target = nil }
            }
        }
    }
}
