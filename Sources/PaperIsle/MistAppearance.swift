import SwiftUI
import OSLog

/// Stored separately from document and library data. An unknown appearance from a
/// later release must not make an otherwise valid set of mounts unreadable.
struct MistAppearance: Equatable, Codable {
    enum Tone: String, Codable, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return "跟随系统"
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }

        var scheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    private enum CodingKeys: CodingKey { case tone, glass, style, outline, documentTheme, projectDisplay }
    var style = PaperStyle.mist
    var documentTheme = DocumentTheme.standard
    var projectDisplay = PlanProjectDisplay.automatic
    var outline = true
    static var firstRun: Self {
        var value = Self()
        value.style = .plain
        return value
    }
    var tone: Tone = .system
    var glass = true

    init() {}

    init(from decoder: Decoder) throws {
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else {
            Desktop.log.warning("Invalid appearance, using default presentation")
            return
        }
        if fields.contains(.style) {
            if let name = try? fields.decode(PaperStyle.self, forKey: .style) { style = name }
            else { Desktop.log.warning("Unknown interface style, falling back to mist") }
        }
        if fields.contains(.documentTheme) {
            if let theme = try? fields.decode(DocumentTheme.self, forKey: .documentTheme) { documentTheme = theme }
            else { Desktop.log.warning("Invalid document theme, following the interface") }
        }
        if fields.contains(.projectDisplay) {
            if let mode = try? fields.decode(PlanProjectDisplay.self, forKey: .projectDisplay) {
                projectDisplay = mode
            } else {
                Desktop.log.warning("Unknown project display, using automatic project paths")
            }
        }
        if fields.contains(.outline) {
            if let value = try? fields.decode(Bool.self, forKey: .outline) { outline = value }
            else { Desktop.log.warning("Invalid reading outline preference, using automatic layout") }
        }
        if fields.contains(.tone) {
            if let choice = try? fields.decode(Tone.self, forKey: .tone) { tone = choice }
            else { Desktop.log.warning("Unknown window appearance, using the system setting") }
        }
        if fields.contains(.glass) {
            if let enabled = try? fields.decode(Bool.self, forKey: .glass) { glass = enabled }
            else { Desktop.log.warning("Invalid glass preference, using default presentation") }
        }
    }
}

extension Workspace {
    var appearance: MistAppearance {
        get { local.appearance ?? MistAppearance() }
        set {
            guard newValue != appearance else { return }
            let displayChanged = appearance.projectDisplay != newValue.projectDisplay
            update { $0.appearance = newValue }
            if local.appearance == newValue {
                if displayChanged {
                    PlanArchivePolicy.log.info("Project display saved, mode=\(newValue.projectDisplay.rawValue, privacy: .public)")
                }
                Desktop.log.info("Appearance saved style=\(newValue.style.rawValue, privacy: .public) documentTheme=\(newValue.documentTheme.rawValue, privacy: .public) outline=\(newValue.outline) tone=\(newValue.tone.rawValue, privacy: .public) glass=\(newValue.glass)")
            }
        }
    }
}

enum MistLayout {
    static let barHeight: CGFloat = 76
    static let controlHeight: CGFloat = 58
    static let coastHeight: CGFloat = 126
    static let fadeStart: CGFloat = 0.60
    static let toolbarInset: CGFloat = 16
    static let lightsClearance: CGFloat = 84
    static let interval: CGFloat = 10
    static let gap: CGFloat = 6
    static let compact: CGFloat = 2
    static let buttonInset: CGFloat = 5
    static let verticalInset: CGFloat = 4
    static let sidebarRadius: CGFloat = 14
    static let sidebarInset: CGFloat = 5
    static let menuWidth: CGFloat = 28
    static let separator: CGFloat = 1
    static let brandTracking: CGFloat = 1
    static let rim: CGFloat = 0.8
    static let glint = 0.78, darkGlint = 0.22
    static let tint = 0.57, darkTint = 0.66
    static let contour = 0.57
    static let brandSize: CGFloat = 15
    static let toolbarFont: CGFloat = 13
    static let typeSize: CGFloat = 16
    static let back = "返回知识库目录 ⌘1"
    static let title = "外观"
    static let glass = "雾青玻璃"
    static let systemSolid = "系统实色"
    static let help = "为工具栏和侧栏启用玻璃效果，在专注阅读时显示雾岭。"
    static let reduced = "系统已减少透明度或提高对比度，暂时使用实色。"
    static let sunlight = "sun.max"
    static let moon = "moon"
    static let toLight = "切换为浅色"
    static let toDark = "切换为深色"
}

enum MistMaterial: Equatable {
    case solid, frosted, liquid

    static var supportsLiquidGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }

    static func resolve(enabled: Bool, reduced: Bool, increasedContrast: Bool,
                        native: Bool = supportsLiquidGlass) -> Self {
        guard enabled, !reduced, !increasedContrast else { return .solid }
        return native ? .liquid : .frosted
    }
}

private struct MistMaterialKey: EnvironmentKey {
    static let defaultValue = MistMaterial.solid
}

extension EnvironmentValues {
    var mistMaterial: MistMaterial {
        get { self[MistMaterialKey.self] }
        set { self[MistMaterialKey.self] = newValue }
    }
}

/// Apply the material to the group, never to individual icons or the reading surface.
private struct MistSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.mistMaterial) private var material
    @Environment(\.colorScheme) private var scheme
    let shape: S
    let fallback: Color

    @ViewBuilder func body(content: Content) -> some View {
        if material == .solid {
            content.background(fallback, in: shape)
                .overlay(shape.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false))
        } else {
            // A stable base keeps secondary labels legible when the window is
            // inactive or the compositor omits the live backdrop.
            let dark = scheme == .dark
            let base = dark ? Ink.wash.opacity(MistLayout.darkTint) : fallback.opacity(MistLayout.tint)
            let rim = LinearGradient(colors: [.white.opacity(dark ? MistLayout.darkGlint : MistLayout.glint),
                                              Ink.edge.opacity(MistLayout.contour)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)
            live(content.background(base, in: shape))
                .overlay(shape.strokeBorder(rim, lineWidth: MistLayout.rim).allowsHitTesting(false))
        }
    }

    @ViewBuilder private func live<V: View>(_ content: V) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), material == .liquid {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
        #else
        content.background(.regularMaterial, in: shape)
        #endif
    }
}

extension View {
    func mistCapsule() -> some View {
        modifier(MistSurface(shape: Capsule(), fallback: Ink.sheet))
    }

    func mistTools() -> some View {
        padding(.horizontal, MistLayout.buttonInset).padding(.vertical, MistLayout.verticalInset)
            .mistCapsule()
    }
}

struct MistSidebar: View {
    @Environment(\.paperStyle) private var style
    @Environment(\.mistMaterial) private var material

    var body: some View {
        ZStack {
            if style == .plain {
                RoundedRectangle(cornerRadius: PaperLayout.sideRadius, style: .continuous)
                    .fill(Ink.sheet)
                    .shadow(color: .black.opacity(PaperLayout.shadow), radius: PaperLayout.shadowRadius)
                    .overlay {
                        RoundedRectangle(cornerRadius: PaperLayout.sideRadius, style: .continuous)
                            .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
                    }
                    .padding(MistLayout.gap)
            } else if material == .solid {
                Ink.sidebar
            } else {
                LinearGradient(colors: [Ink.selected, Ink.chrome, Ink.sidebar],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Color.clear.modifier(MistSurface(shape: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius),
                                                 fallback: Ink.sidebar))
                    .padding(MistLayout.sidebarInset)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct AppearanceSettings: View {
    @ObservedObject var model: Workspace
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            Text(PaperStyle.label).frame(width: PaperLayout.optionLabel, alignment: .leading)
            Picker(PaperStyle.label, selection: $model.appearance.style) {
                ForEach(PaperStyle.allCases, id: \.self) { style in
                    Text(style.title).tag(style)
                }
            }.labelsHidden().pickerStyle(.segmented).frame(width: PaperLayout.styleWidth)
                .help(PaperStyle.explanation)
            Spacer()
            if model.appearance.style == .plain {
                Toggle(PaperStyle.outline, isOn: $model.appearance.outline)
            } else {
                Toggle(MistLayout.glass, isOn: $model.appearance.glass)
                    .help(reduced || contrast == .increased ? MistLayout.reduced : MistLayout.help)
            }
        }
        HStack(spacing: MistLayout.interval) {
            Text(MistLayout.title).frame(width: PaperLayout.optionLabel, alignment: .leading)
            Picker(MistLayout.title, selection: $model.appearance.tone) {
                ForEach(MistAppearance.Tone.allCases, id: \.self) { tone in
                    Text(tone.title).tag(tone)
                }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            Spacer()
            if model.appearance.style == .mist, reduced || contrast == .increased {
                Text(MistLayout.systemSolid).font(.caption).foregroundStyle(Ink.secondary).help(MistLayout.reduced)
            }
        }
        DocumentThemeSetting(model: model)
    }
}
