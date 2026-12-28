import SwiftUI

struct WeekVarianceList: View {
    enum Tone: Sendable {
        case normal, warm, accent

        var color: Color {
            switch self {
            case .normal: Ink.primary
            case .warm: WeekPlanStyle.amber
            case .accent: Ink.accent
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: UUID
        let title: String
        let planned: String
        let actual: String
        let result: String
        let tone: Tone
        let canOpen: Bool
    }

    private typealias Style = WeekPlanStyle
    private enum UI {
        static let task = "任务", empty = "当前范围暂无任务"
        static let titleLines = 2
        static let titleWidth: CGFloat = 170, valueWidth: CGFloat = 114
    }

    let rows: [Row]
    let plannedTitle: String
    let actualTitle: String
    let resultTitle: String
    let open: (UUID) -> Void

    var body: some View {
        if rows.isEmpty {
            Text(UI.empty).foregroundStyle(Ink.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Style.gap)
        } else {
            ViewThatFits(in: .horizontal) {
                table(compact: false)
                table(compact: true)
            }
        }
    }

    private func table(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: Style.gap) {
            HStack(spacing: Style.dayInset) {
                if !compact {
                    Text(UI.task).frame(minWidth: UI.titleWidth, maxWidth: .infinity, alignment: .leading)
                }
                values(plannedTitle, actualTitle, resultTitle, compact: compact, tone: nil)
            }.font(.callout.weight(.medium)).foregroundStyle(Ink.secondary)
            ForEach(rows) { row in
                Divider()
                if compact {
                    title(row)
                    values(row.planned, row.actual, row.result, compact: true, tone: row.tone)
                } else {
                    HStack(spacing: Style.dayInset) {
                        title(row)
                            .frame(minWidth: UI.titleWidth, idealWidth: UI.titleWidth,
                                   maxWidth: .infinity, alignment: .leading)
                        values(row.planned, row.actual, row.result, compact: false, tone: row.tone)
                    }
                }
            }
        }
    }

    private func values(_ planned: String, _ actual: String, _ result: String,
                        compact: Bool, tone: Tone?) -> some View {
        HStack(spacing: Style.dayCountSpacing) {
            cell(planned, compact: compact)
            cell(actual, compact: compact)
            cell(result, compact: compact).foregroundStyle(tone?.color ?? Ink.secondary)
        }.monospacedDigit()
    }

    private func cell(_ text: String, compact: Bool) -> some View {
        Text(verbatim: text).multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: compact ? .zero : UI.valueWidth,
                   maxWidth: compact ? .infinity : UI.valueWidth, alignment: .trailing)
    }

    @ViewBuilder private func title(_ row: Row) -> some View {
        let label = Text(verbatim: row.title).lineLimit(UI.titleLines)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        if row.canOpen {
            Button { activate(row.id) } label: { label.foregroundStyle(Ink.accent) }
                .buttonStyle(.plain).help(row.title)
        } else {
            label.foregroundStyle(Ink.primary).help(row.title)
        }
    }

    func activate(_ id: UUID) {
        guard rows.contains(where: { $0.id == id && $0.canOpen }) else { return }
        open(id)
    }
}
