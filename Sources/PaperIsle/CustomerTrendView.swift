import Charts
import IsleCore
import SwiftUI

struct CustomerTrendView: View {
    private enum Config {
        static let minWidth: CGFloat = 520
        static let idealWidth: CGFloat = 640
        static let minHeight: CGFloat = 540
        static let idealHeight: CGFloat = 656
        static let outerPadding: CGFloat = 16
        static let sectionSpacing: CGFloat = 12
        static let controlSpacing: CGFloat = 8
        static let rowSpacing: CGFloat = 2
        static let taskSpacing: CGFloat = 6
        static let cellPaddingHorizontal: CGFloat = 8
        static let cellPaddingVertical: CGFloat = 5
        static let cardPadding: CGFloat = 10
        static let cornerRadius: CGFloat = 8
        static let rowCornerRadius: CGFloat = 6
        static let badgePaddingHorizontal: CGFloat = 6
        static let badgePaddingVertical: CGFloat = 2
        static let badgeCornerRadius: CGFloat = 4
        static let chartHeight: CGFloat = 150
        static let tableMinHeight: CGFloat = 120
        static let tableMaxHeight: CGFloat = 170
        static let taskListMinHeight: CGFloat = 110
        static let periodColumnWidth: CGFloat = 68
        static let countColumnWidth: CGFloat = 42
        static let ratioColumnWidth: CGFloat = 64
        static let coverageColumnWidth: CGFloat = 62
        static let minutesColumnWidth: CGFloat = 68
        static let pickerMaxWidth: CGFloat = 220
        static let minSpacer: CGFloat = 8
        static let unselectedBarOpacity: Double = 0.45
        static let selectedRowOpacity: Double = 0.16
        static let badgeBackgroundOpacity: Double = 0.12
        static let taskTitleLineLimit = 2
    }

    private enum Copy {
        static let title = "客户趋势"
        static let close = "关闭"
        static let customerPicker = "选择客户"
        static let chartTitle = "实际完成趋势"
        static let quarter = "季度起始月", month = "月份"
        static let periodStartAxis = "周期起始日"
        static let completedAxis = "完成数"
        static let periodsTitle = "周期明细"
        static let periodColumn = "周期起始"
        static let completedColumn = "完成"
        static let leafColumn = "末级"
        static let plannedColumn = "完成/计划"
        static let lateColumn = "超期"
        static let coverageColumn = "记录覆盖"
        static let minutesColumn = "累计工时"
        static let unrecorded = "未记录"
        static let tasksTitle = "完成任务"
        static let noProject = "无项目"
        static let noData = "暂无客户趋势数据", noRecords = "无记录"
        static let noPeriods = "暂无周期数据"
        static let noCompletedTasks = "该周期暂无已完成任务"
        static let previousPeriod = "上一周期"
        static let nextPeriod = "下一周期"
        static let previousIcon = "chevron.left"
        static let nextIcon = "chevron.right"

        static func minutes(_ value: Int) -> String {
            "\(value) 分钟"
        }

        static func chartAccessibilityLabel(_ customerLabel: String) -> String {
            "\(customerLabel)实际完成趋势柱状图，横轴为周期起始日"
        }

        static func completedAccessibilityValue(_ count: Int) -> String {
            "完成 \(count) 项"
        }

        static func periodAccessibilityLabel(
            period: String,
            completed: Int,
            leaf: Int,
            finished: Int,
            planned: Int,
            late: Int,
            coverage: String,
            minutes: String
        ) -> String {
            "周期起始 \(period)，完成 \(completed)，末级 \(leaf)，期内计划且完成 \(finished)/\(planned)，超期完成 \(late)，记录覆盖 \(coverage)，累计工时 \(minutes)"
        }

        static func taskSectionTitle(period: String, count: Int) -> String {
            "\(tasksTitle) · \(period)（\(count) 项）"
        }
    }

    let series: [CustomerTrend]

    @Environment(\.dismiss) private var dismiss
    @UIState private var selectedCustomerID: String? = nil
    @UIState private var selectedPeriodStart: Date? = nil

    private var activeCustomer: CustomerTrend? {
        if let selectedCustomerID,
           let match = series.first(where: { $0.id == selectedCustomerID }) {
            return match
        }
        return series.first
    }

    private var activeRows: [ReportFacts] {
        activeCustomer?.rows ?? []
    }

    private var activeRow: ReportFacts? {
        guard !activeRows.isEmpty else { return nil }
        if let selectedPeriodStart,
           let match = activeRows.first(where: { $0.period.start == selectedPeriodStart }) {
            return match
        }
        return activeRows.last
    }

    private var activeRowIndex: Int? {
        guard let activeRow else { return nil }
        return activeRows.firstIndex(where: { $0.period.start == activeRow.period.start })
    }

    private var customerSelectionBinding: Binding<String> {
        Binding(
            get: { activeCustomer?.id ?? "" },
            set: { newID in
                selectedCustomerID = newID
                selectedPeriodStart = nil
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Config.sectionSpacing) {
            header
            if let customer = activeCustomer {
                if !customer.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(customer.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.disabled)
                }
                Text(PeriodUI.comparison).font(.caption).foregroundStyle(.secondary)
                chartSection(for: customer)
                periodTableSection
                taskDrillDownSection
            } else {
                emptyState(Copy.noData)
            }
        }
        .padding(Config.outerPadding)
        .frame(
            minWidth: Config.minWidth,
            idealWidth: Config.idealWidth,
            minHeight: Config.minHeight,
            idealHeight: Config.idealHeight
        )
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) {
            stepPeriod(by: 1) ? .handled : .ignored
        }
        .onKeyPress(.leftArrow) {
            stepPeriod(by: -1) ? .handled : .ignored
        }
        .onKeyPress(.downArrow) {
            stepPeriod(by: -1) ? .handled : .ignored
        }
        .onKeyPress(.rightArrow) {
            stepPeriod(by: 1) ? .handled : .ignored
        }
    }

    private var header: some View {
        HStack(spacing: Config.controlSpacing) {
            Text(Copy.title)
                .font(.title3.weight(.semibold))
            if series.count > 1 {
                Picker(Copy.customerPicker, selection: customerSelectionBinding) {
                    ForEach(series) { item in
                        Text(item.label).tag(item.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: Config.pickerMaxWidth, alignment: .leading)
                .accessibilityLabel(Copy.customerPicker)
            } else if let customer = activeCustomer {
                Text(customer.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Config.minSpacer)
            Button(Copy.close) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    private func chartSection(for customer: CustomerTrend) -> some View {
        VStack(alignment: .leading, spacing: Config.controlSpacing) {
            HStack(alignment: .firstTextBaseline) {
                Text(Copy.chartTitle)
                    .font(.headline)
                Spacer(minLength: Config.minSpacer)
                Text(activeRow?.period.unit == .quarter ? Copy.quarter : Copy.month)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if activeRows.isEmpty {
                emptyCard(Copy.noPeriods, height: Config.chartHeight)
            } else {
                Chart(activeRows, id: \.period.start) { row in
                    let isSelected = row.period.start == activeRow?.period.start
                    BarMark(
                        x: .value(Copy.periodStartAxis, row.period.start, unit: chartUnit(for: row.period.unit)),
                        y: .value(Copy.completedAxis, row.completed.count)
                    )
                    .foregroundStyle(
                        isSelected
                            ? Color.accentColor
                            : Color.accentColor.opacity(Config.unselectedBarOpacity)
                    )
                    .accessibilityLabel(periodLabel(row))
                    .accessibilityValue(row.observed ? Copy.completedAccessibilityValue(row.completed.count) : Copy.noRecords)
                }
                .chartXAxisLabel(Copy.periodStartAxis)
                .chartYAxisLabel(Copy.completedAxis)
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture().onEnded { value in
                                    selectPeriod(at: value.location, proxy: proxy, geometry: geometry)
                                }
                            )
                    }
                }
                .frame(height: Config.chartHeight)
                .padding(Config.cardPadding)
                .background(cardBackground)
                .accessibilityLabel(Copy.chartAccessibilityLabel(customer.label))
            }
        }
    }

    private var periodTableSection: some View {
        VStack(alignment: .leading, spacing: Config.controlSpacing) {
            Text(Copy.periodsTitle)
                .font(.headline)
            VStack(spacing: 0) {
                periodHeaderRow
                Divider()
                if activeRows.isEmpty {
                    emptyState(Copy.noPeriods)
                        .frame(minHeight: Config.tableMinHeight, maxHeight: Config.tableMaxHeight)
                } else {
                    ScrollView {
                        LazyVStack(spacing: Config.rowSpacing) {
                            ForEach(activeRows.reversed(), id: \.period.start) { row in
                                periodRowButton(row)
                            }
                        }
                        .padding(.vertical, Config.rowSpacing)
                    }
                    .frame(minHeight: Config.tableMinHeight, maxHeight: Config.tableMaxHeight)
                }
            }
            .background(cardBackground)
        }
    }

    private var periodHeaderRow: some View {
        HStack(spacing: Config.controlSpacing) {
            Text(Copy.periodColumn)
                .frame(width: Config.periodColumnWidth, alignment: .leading)
            Text(Copy.completedColumn)
                .frame(width: Config.countColumnWidth, alignment: .trailing)
            Text(Copy.leafColumn)
                .frame(width: Config.countColumnWidth, alignment: .trailing)
            Text(Copy.plannedColumn)
                .frame(width: Config.ratioColumnWidth, alignment: .trailing)
            Text(Copy.lateColumn)
                .frame(width: Config.countColumnWidth, alignment: .trailing)
            Text(Copy.coverageColumn)
                .frame(width: Config.coverageColumnWidth, alignment: .trailing)
            Text(Copy.minutesColumn)
                .frame(minWidth: Config.minutesColumnWidth, maxWidth: .infinity, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, Config.cellPaddingHorizontal)
        .padding(.vertical, Config.cellPaddingVertical)
    }

    private func periodRowButton(_ row: ReportFacts) -> some View {
        let isSelected = row.period.start == activeRow?.period.start
        let period = periodLabel(row)
        let coverage = coverageText(for: row)
        let minutes = minutesText(for: row)

        return Button {
            selectedPeriodStart = row.period.start
        } label: {
            HStack(spacing: Config.controlSpacing) {
                Text(period)
                    .frame(width: Config.periodColumnWidth, alignment: .leading)
                Text(row.observed ? String(row.completed.count) : Copy.noRecords)
                    .frame(width: Config.countColumnWidth, alignment: .trailing)
                Text("\(row.leaf)")
                    .frame(width: Config.countColumnWidth, alignment: .trailing)
                Text("\(row.finished)/\(row.planned)")
                    .frame(width: Config.ratioColumnWidth, alignment: .trailing)
                Text("\(row.late)")
                    .frame(width: Config.countColumnWidth, alignment: .trailing)
                Text(coverage)
                    .frame(width: Config.coverageColumnWidth, alignment: .trailing)
                Text(minutes)
                    .frame(minWidth: Config.minutesColumnWidth, maxWidth: .infinity, alignment: .trailing)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, Config.cellPaddingHorizontal)
            .padding(.vertical, Config.cellPaddingVertical)
            .background(
                RoundedRectangle(cornerRadius: Config.rowCornerRadius, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(Config.selectedRowOpacity) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            row.observed ? Copy.periodAccessibilityLabel(
                period: period,
                completed: row.completed.count,
                leaf: row.leaf,
                finished: row.finished,
                planned: row.planned,
                late: row.late,
                coverage: coverage,
                minutes: minutes
            ) : period + PlanReport.Format.separator + Copy.noRecords
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var taskDrillDownSection: some View {
        VStack(alignment: .leading, spacing: Config.controlSpacing) {
            HStack(spacing: Config.controlSpacing) {
                if let activeRow {
                    Text(Copy.taskSectionTitle(period: periodLabel(activeRow), count: activeRow.completed.count))
                        .font(.headline)
                        .lineLimit(1)
                } else {
                    Text(Copy.tasksTitle)
                        .font(.headline)
                }
                Spacer(minLength: Config.minSpacer)
                periodStepControls
            }
            Group {
                if let activeRow, !activeRow.completed.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Config.taskSpacing) {
                            ForEach(activeRow.completed, id: \.reviewIdentity) { item in
                                taskRow(item)
                            }
                        }
                        .padding(Config.cardPadding)
                    }
                } else {
                    emptyState(Copy.noCompletedTasks)
                }
            }
            .frame(minHeight: Config.taskListMinHeight, maxHeight: .infinity)
            .background(cardBackground)
        }
    }

    private var periodStepControls: some View {
        HStack(spacing: Config.controlSpacing) {
            Button {
                _ = stepPeriod(by: -1)
            } label: {
                Image(systemName: Copy.previousIcon)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canStepPeriod(by: -1))
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .help(Copy.previousPeriod)
            .accessibilityLabel(Copy.previousPeriod)

            Button {
                _ = stepPeriod(by: 1)
            } label: {
                Image(systemName: Copy.nextIcon)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canStepPeriod(by: 1))
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .help(Copy.nextPeriod)
            .accessibilityLabel(Copy.nextPeriod)
        }
    }

    private func taskRow(_ item: PlanItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Config.controlSpacing) {
            Text(projectName(for: item))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Config.badgePaddingHorizontal)
                .padding(.vertical, Config.badgePaddingVertical)
                .background(
                    RoundedRectangle(cornerRadius: Config.badgeCornerRadius, style: .continuous)
                        .fill(Color.secondary.opacity(Config.badgeBackgroundOpacity))
                )
                .lineLimit(1)
            Text(item.title)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(Config.taskTitleLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: Config.cornerRadius, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: Config.cornerRadius, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor))
            )
    }

    private func emptyCard(_ message: String, height: CGFloat) -> some View {
        emptyState(message)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background(cardBackground)
    }

    private func emptyState(_ message: String) -> some View {
        Text(message)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(Config.cardPadding)
    }

    private func periodLabel(_ row: ReportFacts) -> String {
        PlanReport.Format.date(row.period.start, month: true)
    }

    private func coverageText(for row: ReportFacts) -> String {
        guard row.recorded > 0 else { return Copy.unrecorded }
        return "\(row.recorded)/\(row.completed.count)"
    }

    private func minutesText(for row: ReportFacts) -> String {
        guard row.recorded > 0 else { return Copy.unrecorded }
        return Copy.minutes(row.minutes)
    }

    private func projectName(for item: PlanItem) -> String {
        if let name = item.project?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return Copy.noProject
    }

    private func chartUnit(for unit: ReportPeriod.Unit) -> Calendar.Component {
        switch unit {
        case .week: .weekOfYear
        case .month: .month
        case .quarter: .quarter
        }
    }

    private func selectPeriod(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        guard !activeRows.isEmpty,
              let plotFrame = proxy.plotFrame else { return }
        let origin = geometry[plotFrame].origin
        let xPosition = location.x - origin.x
        guard let date = proxy.value(atX: xPosition, as: Date.self),
              let match = activeRows.first(where: { $0.period.contains(date) }) else { return }
        selectedPeriodStart = match.period.start
    }

    private func canStepPeriod(by delta: Int) -> Bool {
        guard let currentIndex = activeRowIndex else { return false }
        let nextIndex = currentIndex + delta
        return activeRows.indices.contains(nextIndex)
    }

    @discardableResult
    private func stepPeriod(by delta: Int) -> Bool {
        guard let currentIndex = activeRowIndex else { return false }
        let nextIndex = currentIndex + delta
        guard activeRows.indices.contains(nextIndex) else { return false }
        selectedPeriodStart = activeRows[nextIndex].period.start
        return true
    }
}
