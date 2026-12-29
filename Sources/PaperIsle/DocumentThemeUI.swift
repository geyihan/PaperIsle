import SwiftUI

enum DocumentMetrics {
    static let stripe: CGFloat = 4, inset: CGFloat = 12, radius: CGFloat = 8
    static let rule: CGFloat = 1, shortWidth: CGFloat = 40, shortHeight: CGFloat = 4, gap: CGFloat = 6
    static let headingGap: CGFloat = 24, blockGap: CGFloat = 16
    static let firstHeading = 1
    static let sample = "Aa"
}

struct DocumentThemeOptions: View {
    @ObservedObject var model: Workspace

    var body: some View {
        Picker(DocumentTheme.label, selection: $model.appearance.documentTheme) {
            ForEach(DocumentTheme.allCases, id: \.self) { theme in
                Text(theme.title).tag(theme)
            }
        }
    }
}

struct DocumentThemeMenu: View {
    @ObservedObject var model: Workspace

    var body: some View {
        Menu {
            DocumentThemeOptions(model: model).pickerStyle(.inline)
        } label: {
            Text(DocumentMetrics.sample).font(.system(size: MistLayout.typeSize, design: .serif))
                .frame(width: MistLayout.menuWidth)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(DocumentTheme.label).accessibilityValue(model.appearance.documentTheme.title)
        .help(DocumentTheme.label + " · " + model.appearance.documentTheme.title)
    }
}

struct DocumentThemeSetting: View {
    private enum Layout {
        static let width: CGFloat = 36, height: CGFloat = 26, radius: CGFloat = 5, ring: CGFloat = 2
        static let description = "只调整阅读、编辑和预览区，保存在本机。"
    }

    @ObservedObject var model: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            PreferencesRow(DocumentTheme.label, hint: Layout.description) {
                DocumentThemeOptions(model: model)
                    .labelsHidden().pickerStyle(.menu).frame(width: PaperLayout.styleWidth)
                    .accessibilityLabel(DocumentTheme.label)
            }
            HStack(spacing: DocumentMetrics.gap) {
                ForEach(DocumentTheme.allCases, id: \.self) { theme in
                    let palette = theme.palette
                    let selected = model.appearance.documentTheme == theme
                    let shape = RoundedRectangle(cornerRadius: Layout.radius)
                    Button {
                        model.appearance.documentTheme = theme
                    } label: {
                        Text(DocumentMetrics.sample).font(.system(size: MistLayout.typeSize, weight: .medium))
                            .foregroundStyle(palette.map { Color(nsColor: $0.accent) } ?? Ink.accent)
                            .frame(width: Layout.width, height: Layout.height)
                            .background(palette.map { Color(nsColor: $0.canvas) } ?? Ink.paper, in: shape)
                            .overlay { shape.strokeBorder(selected ? Ink.accent : Ink.edge,
                                                          lineWidth: selected ? Layout.ring : DocumentMetrics.rule) }
                    }
                    .buttonStyle(.plain).help(theme.title).accessibilityLabel(theme.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }
}
