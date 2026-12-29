import SwiftUI

/// The personal index has already verified unique executions, grouped each
/// at most once, and clipped all matching work to the local day and to now.
struct TodayOverviewTotals: Equatable, Sendable {
    let pending: Int
    let completed: Int
    let overdue: Int
    let seconds: Int

    init(page: OmniTodayIndex.Page) {
        pending = page.pending
        completed = page.completed
        overdue = page.rows(in: .overdue).count
        seconds = page.personalSeconds
    }
}

struct TodayOverview: View {
    private enum UI {
        static let finished = "今日完成", overdue = "已逾期", effort = "今日投入"
        static let barWidth: CGFloat = 106
        static func ratio(_ completed: Int, _ total: Int) -> String { "\(completed) / \(total)" }
        static let clock = "clock", check = "checkmark.circle", late = "exclamationmark.circle"
        static let close = "收尾与日报", closeIcon = "moon.stars"
        static let scope = "按当前筛选汇总全部状态，每项只计一次。投入按今天实际发生的时段统计，含其他日期完成的任务。"
        static let wholeDay = "收尾范围为整个工作范围内的当天安排，不受当前清单筛选影响。"
        static let confirm = "查看整日收尾"
        static let cancel = "取消"
        static let notice = "收尾会包含筛选以外的任务"
        static let detail = "将按整个工作范围查看今天的安排。打开预览不会自动改期。"
    }
    let totals: TodayOverviewTotals
    let filtered: Bool
    let closeDay: () -> Void
    let showsToggle: Bool
    @Binding var collapsed: Bool
    @UIState private var explaining = false

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            ViewThatFits(in: .horizontal) {
                statistics(compact: false).fixedSize()
                statistics(compact: true).fixedSize()
            }.help(UI.scope)
            Spacer(minLength: .zero)
            if showsToggle {
                Button { collapsed.toggle() } label: {
                    Label(collapsed ? OmniTodayUI.expand : OmniTodayUI.collapse, systemImage: OmniTodayUI.agendaIcon)
                }.fixedSize()
            }
            Button {
                if filtered { explaining = true } else { closeDay() }
            } label: { Label(UI.close, systemImage: UI.closeIcon) }
                .fixedSize().help(UI.wholeDay)
                .confirmationDialog(UI.notice, isPresented: $explaining, titleVisibility: .visible) {
                    Button(UI.confirm, action: closeDay)
                    Button(UI.cancel, role: .cancel) {}
                } message: { Text(UI.detail) }
        }
        .padding(.horizontal, MistLayout.toolbarInset)
        .padding(.vertical, MistLayout.interval)
        .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .padding(.horizontal, PlannerLayout.margin)
        .padding(.bottom, MistLayout.interval)
    }

    private func statistics(compact: Bool) -> some View {
        HStack(spacing: compact ? MistLayout.gap : PlannerLayout.margin) {
            let total = totals.completed + totals.pending
            metric(UI.finished, UI.check, UI.ratio(totals.completed, total), Ink.completion, compact)
            if !compact, total > .zero {
                ProgressView(value: Double(totals.completed), total: Double(total))
                    .tint(Ink.completion).frame(width: UI.barWidth).accessibilityHidden(true)
            }
            if totals.overdue > .zero {
                metric(UI.overdue, UI.late, String(totals.overdue), PlanCalendarLayout.amber, compact)
            }
            metric(UI.effort, UI.clock, PlanWorkFormat.duration(totals.seconds), Ink.accent, compact)
        }
    }

    private func metric(_ title: String, _ symbol: String, _ value: String, _ tint: Color, _ compact: Bool) -> some View {
        HStack(spacing: MistLayout.gap) {
            Image(systemName: symbol).foregroundStyle(tint)
            if !compact { Text(title).foregroundStyle(Ink.secondary) }
            Text(verbatim: value).font(.headline).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue(value)
        .help(title)
    }
}
