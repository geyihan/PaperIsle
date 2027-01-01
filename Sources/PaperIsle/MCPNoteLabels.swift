import SwiftUI

fileprivate enum MCPNoteLabelSpec {
    static let labelRowSpacing: CGFloat = 10
    static let labelTextSpacing: CGFloat = 2
    static let sourcesRowSpacing: CGFloat = 8
    static let chipSpacing: CGFloat = 6
    static let chipHorizontalPadding: CGFloat = 8
    static let chipVerticalPadding: CGFloat = 3
    static let chipCornerRadius: CGFloat = 6
    static let sourceChipMaxWidth: CGFloat = 180
    static let singleLineLimit = 1
    static let excerptLineLimit = 2
    static let sourcesHeading = "关联来源"

    static func sourceCountText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(count) 篇来源"
    }
}

@MainActor struct MCPNoteLabel: View {
    let title: String
    let excerpt: String
    let count: Int

    var body: some View {
        HStack(alignment: .top, spacing: MCPNoteLabelSpec.labelRowSpacing) {
            VStack(alignment: .leading, spacing: MCPNoteLabelSpec.labelTextSpacing) {
                Text(verbatim: title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(MCPNoteLabelSpec.singleLineLimit)
                    .truncationMode(.tail)
                if !excerpt.isEmpty {
                    Text(verbatim: excerpt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(MCPNoteLabelSpec.excerptLineLimit)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let countText = MCPNoteLabelSpec.sourceCountText(count) {
                Text(verbatim: countText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(MCPNoteLabelSpec.singleLineLimit)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .contentShape(Rectangle())
    }
}

@MainActor struct MCPNoteSources: View {
    let names: [String]

    var body: some View {
        if !names.isEmpty {
            HStack(alignment: .center, spacing: MCPNoteLabelSpec.sourcesRowSpacing) {
                Text(verbatim: MCPNoteLabelSpec.sourcesHeading)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(MCPNoteLabelSpec.singleLineLimit)
                    .fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MCPNoteLabelSpec.chipSpacing) {
                        ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                            Text(verbatim: name)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(MCPNoteLabelSpec.singleLineLimit)
                                .truncationMode(.tail)
                                .padding(.horizontal, MCPNoteLabelSpec.chipHorizontalPadding)
                                .padding(.vertical, MCPNoteLabelSpec.chipVerticalPadding)
                                .frame(maxWidth: MCPNoteLabelSpec.sourceChipMaxWidth)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: MCPNoteLabelSpec.chipCornerRadius, style: .continuous))
                                .help(Text(verbatim: name))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
