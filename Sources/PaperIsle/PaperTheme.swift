import SwiftUI

enum PaperStyle: String, Codable, CaseIterable, Sendable {
    case mist, plain

    static let label = "界面风格"
    static let outline = "宽窗口显示右侧目录"
    static let explanation = "应用于所有页面，切换后保留阅读和编辑偏好。"
    var title: String {
        switch self {
        case .mist: "雾青"
        case .plain: "简白"
        }
    }
    var symbol: String {
        switch self {
        case .mist: "mountain.2"
        case .plain: "newspaper"
        }
    }
}

private struct PaperStyleKey: EnvironmentKey {
    static let defaultValue = PaperStyle.mist
}

extension EnvironmentValues {
    var paperStyle: PaperStyle {
        get { self[PaperStyleKey.self] }
        set { self[PaperStyleKey.self] = newValue }
    }
}

/// Colors are resolved for each presentation, including sheets and popovers.
/// Never read preferences from disk during drawing or mutate a global palette.
struct PaperSwatch: ShapeStyle, Hashable {
    let mistLight: UInt32
    let mistDark: UInt32
    let plainLight: UInt32
    let plainDark: UInt32

    init(_ mistLight: UInt32, _ mistDark: UInt32, plain: (UInt32, UInt32)) {
        self.mistLight = mistLight
        self.mistDark = mistDark
        (plainLight, plainDark) = plain
    }

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let dark = environment.colorScheme == .dark
        let value = environment.paperStyle == .plain ? (dark ? plainDark : plainLight) : (dark ? mistDark : mistLight)
        return Color.Resolved(red: component(value >> 16), green: component(value >> 8), blue: component(value))
    }

    private func component(_ channel: UInt32) -> Float {
        Float(UInt8(truncatingIfNeeded: channel)) / Float(UInt8.max)
    }
}

enum PaperLayout {
    static let actionHeight: CGFloat = 32
    static let actionInset: CGFloat = 15
    static let actionWeight = Font.system(size: 13, weight: .medium)
    static let pressed = 0.72, disabled = 0.42
    static let barHeight: CGFloat = 56
    static let commandHeight: CGFloat = 34
    static let sideInset: CGFloat = 10
    static let sideWidth: CGFloat = 226
    static let sideRadius: CGFloat = 17
    static let shadow = 0.055
    static let shadowRadius: CGFloat = 7
    static let cornerRadius: CGFloat = 10
    static let settingsHeight: CGFloat = 506
    static let optionLabel: CGFloat = 58
    static let styleWidth: CGFloat = 154
    static let brand = Font.system(size: 17, weight: .semibold)
    static let heading = Font.system(size: 22, weight: .semibold)
    static let smallHeader = Font.system(size: 13, weight: .medium)
}

private struct PaperActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    let primary: Bool
    @UIState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let stroke = primary ? Ink.primary : (hovered || contrast == .increased ? Ink.secondary : Ink.edge)
        configuration.label
            .font(PaperLayout.actionWeight)
            .lineLimit(1)
            .padding(.horizontal, PaperLayout.actionInset)
            .frame(height: PaperLayout.actionHeight)
            .foregroundStyle(primary ? Ink.sheet : Ink.primary)
            .background(primary ? Ink.primary : (hovered ? Ink.wash : Ink.sheet), in: Capsule())
            .overlay(Capsule().strokeBorder(stroke, lineWidth: MistLayout.separator).allowsHitTesting(false))
            .clipShape(Capsule())
            .contentShape(Capsule())
            .opacity(!enabled ? PaperLayout.disabled : (configuration.isPressed ? PaperLayout.pressed : 1))
            .onHover { hovered = $0 }
    }
}

struct PaperProminent: ViewModifier {
    @Environment(\.paperStyle) private var style
    var tinted = false

    @ViewBuilder func body(content: Content) -> some View {
        if style == .plain { content.paperAction() }
        else if tinted { content.buttonStyle(.borderedProminent).tint(Ink.accent).foregroundStyle(Ink.sheet) }
        else { content.buttonStyle(.borderedProminent) }
    }
}

// Menu and picker labels can be drawn by AppKit without the custom SwiftUI
// environment. Resolve their tint in the owning window before crossing that bridge.
private struct PaperControlTint: ViewModifier {
    @Environment(\.paperStyle) private var style
    @Environment(\.colorScheme) private var scheme
    let color: Color

    func body(content: Content) -> some View {
        content.tint(style == .plain ? Color(Ink.resolve(color, style: style, scheme: scheme)) : color)
    }
}

extension View {
    func paperTint(_ color: Color = Ink.accent) -> some View {
        modifier(PaperControlTint(color: color))
    }

    func paperAction(primary: Bool = true) -> some View {
        buttonStyle(PaperActionStyle(primary: primary))
    }

    func paperPanelBackground() -> some View {
        modifier(PaperPanelSurface())
    }

    func themedPrimary() -> some View { modifier(PaperProminent()) }

    func paperPanel(_ style: PaperStyle) -> some View {
        paperPanelBackground()
            .paperTint()
            .environment(\.paperStyle, style)
    }
}

private struct PaperPanelSurface: ViewModifier {
    @Environment(\.paperStyle) private var style

    func body(content: Content) -> some View {
        content.background(style == .plain ? Ink.sheet : Color.clear)
    }
}

struct PaperStyleOptions: View {
    @ObservedObject var model: Workspace
    var body: some View {
        Picker(PaperStyle.label, selection: $model.appearance.style) {
            ForEach(PaperStyle.allCases, id: \.self) { theme in
                Label(theme.title, systemImage: theme.symbol).tag(theme)
            }
        }
        if model.appearance.style == .plain {
            Toggle(PaperStyle.outline, isOn: $model.appearance.outline)
        }
    }
}
