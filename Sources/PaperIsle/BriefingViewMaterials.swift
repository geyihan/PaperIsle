import IsleCore
import SwiftUI

struct BriefingViewMaterials: View {
    private enum UI {
        static let empty = "暂无关联资料"
        static let untitled = "未命名资料"
        static let inaccessible = "来源不可访问"
        static let inspect = "核对来源"
        static let titleLines = 2
        static func sourceLabel(_ title: String) -> String { "\(inspect)，\(title)" }
    }

    let rows: [BriefingMaterials.Row]
    let viewSource: (EntryKey) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
            if rows.isEmpty {
                Text(UI.empty).foregroundStyle(Ink.secondary)
            }
            ForEach(rows) { row in
                material(row)
            }
        }
    }

    private func material(_ row: BriefingMaterials.Row) -> some View {
        let accessible = row.accessible && row.state != .unavailable
        let title = accessible ? (row.title.clean.isEmpty ? UI.untitled : row.title) : UI.inaccessible
        return HStack(spacing: MistLayout.interval) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: title)
                    .foregroundStyle(accessible ? Ink.primary : Ink.secondary)
                    .lineLimit(UI.titleLines)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(title)
                Text(row.state.rawValue)
                    .font(.caption)
                    .foregroundStyle(row.state == .changed ? Ink.accent : Ink.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if accessible {
                Button(UI.inspect) { viewSource(row.key) }
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel(UI.sourceLabel(title))
            }
        }
    }
}
