import SwiftUI

struct ActivityHistoryList: View {
    struct Row: Identifiable {
        let id: UUID
        let date: Date
        let title: String
        let detail: String
        let status: String
        let success: Bool
    }

    private enum Constants {
        static let emptyText = "暂无记录"
        static let padding: CGFloat = 12
        static let spacing: CGFloat = 8
        static let textSpacing: CGFloat = 2
        static let badgeH: CGFloat = 6
        static let badgeV: CGFloat = 2
        static let radius: CGFloat = 6
        static let badgeOpacity = 0.14
    }

    let rows: [Row]

    var body: some View {
        if rows.isEmpty {
            Text(Constants.emptyText).font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(Constants.padding)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Constants.spacing) {
                    ForEach(rows, content: rowView)
                }.padding(Constants.padding)
            }
        }
    }

    private func rowView(_ row: Row) -> some View {
        let tint: Color = row.success ? .green : .red
        return HStack(spacing: Constants.spacing) {
            Text(row.date, format: .dateTime.month().day().hour().minute())
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            VStack(alignment: .leading, spacing: Constants.textSpacing) {
                Text(row.title).font(.callout.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                if !row.detail.isEmpty { Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !row.status.isEmpty {
                Text(row.status).font(.caption.weight(.medium)).foregroundStyle(tint).lineLimit(1)
                    .padding(.horizontal, Constants.badgeH).padding(.vertical, Constants.badgeV)
                    .background(tint.opacity(Constants.badgeOpacity), in: Capsule())
            }
        }
        .padding(Constants.spacing)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: Constants.radius))
        .accessibilityElement(children: .combine)
    }
}
