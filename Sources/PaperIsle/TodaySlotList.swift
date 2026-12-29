import SwiftUI

struct TodaySlotList: View {
    struct Entry: Identifiable {
        let id: UUID
        let title: String
        let project: String?
        let reason: String
        let duration: String
    }

    let rows: [Entry]
    let select: (UUID) -> Void

    var body: some View {
        if rows.isEmpty {
            Text(verbatim: UI.emptyMessage)
                .font(UI.emptyFont)
                .foregroundStyle(Ink.secondary)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, MistLayout.interval)
                .padding(.vertical, MistLayout.verticalInset)
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: UI.zeroSpacing) {
                    ForEach(rows) { entry in
                        Row(entry: entry, select: select)
                        if entry.id != rows.last?.id {
                            Rectangle()
                                .fill(Ink.edge)
                                .frame(height: UI.dividerHeight)
                                .padding(.horizontal, MistLayout.interval)
                        }
                    }
                }
                .padding(.vertical, MistLayout.verticalInset)
            }
        }
    }
}

private extension TodaySlotList {
    enum UI {
        static let emptyMessage = "暂无匹配"
        static let subtitleSeparator = " · "
        static let chevronSymbol = "chevron.right"
        static let titleFont: Font = .subheadline.weight(.medium)
        static let subtitleFont: Font = .caption
        static let durationFont: Font = .caption.monospacedDigit()
        static let chevronFont: Font = .caption.weight(.semibold)
        static let emptyFont: Font = .subheadline
        static let titleLineLimit = 2
        static let singleLineLimit = 1
        static let zeroSpacing: CGFloat = 0
        static let dividerHeight: CGFloat = 1
        static let rowCornerRadius: CGFloat = 6
        static let hoverOpacity: Double = 0.08
    }

    struct Row: View {
        let entry: Entry
        let select: (UUID) -> Void

        @UIState private var isHovered = false

        var body: some View {
            Button {
                select(entry.id)
            } label: {
                HStack(alignment: .center, spacing: MistLayout.gap) {
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: entry.title)
                            .font(UI.titleFont)
                            .foregroundStyle(Ink.primary)
                            .lineLimit(UI.titleLineLimit)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)

                        if let subtitle {
                            Text(verbatim: subtitle)
                                .font(UI.subtitleFont)
                                .foregroundStyle(Ink.secondary)
                                .lineLimit(UI.singleLineLimit)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: MistLayout.compact) {
                        if let durationText {
                            Text(verbatim: durationText)
                                .font(UI.durationFont)
                                .foregroundStyle(Ink.secondary)
                                .lineLimit(UI.singleLineLimit)
                        }

                        Image(systemName: UI.chevronSymbol)
                            .font(UI.chevronFont)
                            .foregroundStyle(isHovered ? Ink.accent : Ink.secondary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, MistLayout.interval)
                .padding(.vertical, MistLayout.verticalInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: UI.rowCornerRadius)
                        .fill(isHovered ? Ink.accent.opacity(UI.hoverOpacity) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
        }

        private var subtitle: String? {
            let parts = [entry.project, entry.reason]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: UI.subtitleSeparator)
        }

        private var durationText: String? {
            let trimmed = entry.duration.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}
