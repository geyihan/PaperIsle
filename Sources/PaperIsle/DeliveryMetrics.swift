import SwiftUI

struct DeliveryMetrics: View {
    let page: ProjectDelivery

    private enum Spec {
        static let width: CGFloat = 290
        static let spacing: CGFloat = 6
        static let padding: CGFloat = 12
        static let radius: CGFloat = 10
        static let borderWidth: CGFloat = 1
        static let fillOpacity = 0.08
        static let strokeOpacity = 0.2
        static let title = "来源核对"
        static let leafTasks = "末级任务"
        static let completed = "可核对完成"
        static let undated = "完成时间待核"
        static let pendingLabels = ("未完成", "逾期")
        static let milestones = "里程碑"
        static let actual = "实际耗时"
        static let estimated = "预计耗时"
        static let excluded = "已排除"
        static let unrecorded = "未记录"
        static let minuteUnit = "分钟"
        static let sep = " · "
        static let excludedLabels = ("缺失", "父任务", "已取消")
    }

    var body: some View {
        let t = page.totals
        let excludedText = "\(Spec.excludedLabels.0) \(max(0, page.missing))\(Spec.sep)\(Spec.excludedLabels.1) \(max(0, page.parents))\(Spec.sep)\(Spec.excludedLabels.2) \(max(0, page.cancelled))"
        VStack(alignment: .leading, spacing: Spec.spacing) {
            Text(Spec.title).font(.headline).accessibilityAddTraits(.isHeader)
            row(Spec.leafTasks, "\(max(0, t.count))")
            row(Spec.completed, "\(max(0, t.completed))")
            row(Spec.undated, "\(max(0, t.undated))")
            row(Spec.pendingLabels.0, "\(max(0, t.pending))\(Spec.sep)\(Spec.pendingLabels.1) \(max(0, t.overdue))")
            row(Spec.milestones, "\(max(0, t.milestones))")
            Divider()
            row(Spec.actual, duration(t.actualMinutes, covered: t.actualCount, total: t.count))
            row(Spec.estimated, duration(t.estimatedMinutes, covered: t.estimatedCount, total: t.count))
            Divider()
            row(Spec.excluded, excludedText)
        }
        .font(.caption)
        .padding(Spec.padding)
        .frame(width: Spec.width, alignment: .leading)
        .background(Color.secondary.opacity(Spec.fillOpacity), in: RoundedRectangle(cornerRadius: Spec.radius))
        .overlay(RoundedRectangle(cornerRadius: Spec.radius).stroke(Color.secondary.opacity(Spec.strokeOpacity), lineWidth: Spec.borderWidth))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spec.spacing) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: Spec.spacing)
            Text(value).foregroundStyle(.primary).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func duration(_ minutes: Int, covered: Int, total: Int) -> String {
        guard covered > 0 else { return Spec.unrecorded }
        return "\(max(0, minutes)) \(Spec.minuteUnit)（\(covered)/\(max(0, total))）"
    }
}
