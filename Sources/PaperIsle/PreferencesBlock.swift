import SwiftUI

/// Shared by the settings pages and the smaller calendar picker. Keep the
/// surrounding surface independent of both the editor and the card fill.
enum PreferencesSurface {
    static let canvas = Color(PaperSwatch(0xF3F7F7, 0x0D191C, plain: (0xFAFAFA, 0x1C1C1E)))
    static let card = Color(PaperSwatch(0xFFFFFF, 0x192A2D, plain: (0xFFFFFF, 0x28282B)))
    static let line = Color(PaperSwatch(0xDCE6E4, 0x34494B, plain: (0xE9E9EA, 0x404044)))
    static let secondary = Color(PaperSwatch(0x58706D, 0xABC2C0, plain: (0x767679, 0xB3B3B8)))
    static let cardRadius: CGFloat = 16, buttonRadius: CGFloat = 10
    static let rowFont: CGFloat = 14, detailFont: CGFloat = 13, titleFont: CGFloat = 20
    static let sectionGap: CGFloat = 28, rowGap: CGFloat = 16, titleGap: CGFloat = 8
    static let padding: CGFloat = 40, compactPadding: CGFloat = 26
    static let titleInset: CGFloat = 4, cardInset: CGFloat = 20, buttonHeight: CGFloat = 32
    static let closeInset: CGFloat = 14, closeGlyph: CGFloat = 13
    static let closeIcon = "xmark", close = "关闭设置"
    static let hover = 0.06, pressed = 0.11, enabledOpacity = 1.0
}

struct PreferencesBlock<Content: View>: View {
    private typealias Style = PreferencesSurface
    private let title: String
    private let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Style.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(title).font(.system(size: Style.detailFont)).foregroundStyle(Style.secondary)
                .padding(.leading, Style.titleInset).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: Style.rowGap) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Style.cardInset)
                .padding(.vertical, Style.rowGap)
                .background(Style.card, in: shape)
                .overlay { shape.strokeBorder(Style.line, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        }
    }
}

struct PreferencesDivider: View {
    var body: some View {
        Rectangle().fill(PreferencesSurface.line)
            .frame(height: MistLayout.separator)
            .padding(.horizontal, -PreferencesSurface.cardInset)
            .accessibilityHidden(true)
    }
}

struct PreferencesRow<Control: View>: View {
    private typealias Style = PreferencesSurface
    private let title: String
    private let hint: String?
    private let control: Control

    init(_ title: String, hint: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.hint = hint
        self.control = control()
    }

    var body: some View {
        HStack(spacing: PreferencesLayout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                Text(title).font(.system(size: Style.rowFont))
                if let hint {
                    Text(hint).font(.system(size: Style.detailFont)).foregroundStyle(Style.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            control
        }.frame(minHeight: Style.buttonHeight)
    }
}

struct PreferencesActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    private typealias Style = PreferencesSurface

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Style.buttonRadius, style: .continuous)
        configuration.label
            .font(.system(size: Style.detailFont)).foregroundStyle(Ink.primary)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, PreferencesLayout.gap)
            .frame(minHeight: Style.buttonHeight)
            .background(configuration.isPressed ? Ink.primary.opacity(Style.pressed) : Style.card, in: shape)
            .overlay { shape.strokeBorder(Style.line, lineWidth: MistLayout.separator).allowsHitTesting(false) }
            .contentShape(shape)
            .opacity(enabled ? Style.enabledOpacity : ControlLayout.disabledOpacity)
    }
}

struct PreferencesCloseButton: View {
    private typealias Style = PreferencesSurface
    let close: () -> Void
    @UIState private var hovering = false

    var body: some View {
        Button(action: close) {
            Image(systemName: Style.closeIcon)
                .font(.system(size: Style.closeGlyph, weight: .medium))
                .foregroundStyle(Ink.secondary)
                .frame(width: Style.buttonHeight, height: Style.buttonHeight)
                .background(Ink.primary.opacity(hovering ? Style.hover : .zero), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(Style.close).help(Style.close)
    }
}
