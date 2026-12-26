import SwiftUI
import IsleCore

/// A single base directory for the workspace's local stores. Tests can boot
/// real shelves without overriding process-wide preferences or opening user data.
struct WorkspaceFiles: Sendable {
    let home: URL
    var myLibrary: URL { home.appending(path: "Library", directoryHint: .isDirectory) }
    var settings: URL { home.appending(path: "desktop.json") }
    var database: URL { home.appending(path: "Catalogue.sqlite") }
}

enum Desktop {
    static let homeOverride = Policy.homeOverride
    static let home = ProcessInfo.processInfo.environment[homeOverride].flatMap {
        $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
    } ?? URL.applicationSupportDirectory.appending(path: Policy.app, directoryHint: .isDirectory)
    static let files = WorkspaceFiles(home: home)
    static let myLibrary = files.myLibrary
    static let settings = files.settings
    static let backups = home.appending(path: "Recovery", directoryHint: .isDirectory)
    static let sampleFolder = "ExampleLibrary"
    static let showSample = "显示示例知识库"
    static let organizationNotice = "目录和标签需 0.4 以上版本。超过 8 层或 500 个目录时需用纸屿 0.5。"
    static let enrichedNotice = "保存简介、手动顺序、属性或关联后，原库需用纸屿 0.5 或更高版本打开。"
    static let database = files.database
    static let myName = "我的笔记"
    static let scheme = Policy.linkScheme
    static let host = Policy.linkHost
    static let maxMounts = 24
    static let privateFileMode = 0o600
    static let maxSettings = 8 * 1024 * 1024
    static let summaryLength = 80
    static let contextLength = 14
    static let queryDelay: UInt64 = 140_000_000
    static let minSize = CGSize(width: 878, height: 566)
    static let launchSize = CGSize(width: 1120, height: 716)
    static let sidebarWidth: CGFloat = 218
    static let listWidth: CGFloat = 254
    static let toolbarHeight: CGFloat = 52
    static let lineWidth: CGFloat = 668
    static let sheetWidth: CGFloat = 594
    static let dateFormat = Date.FormatStyle.dateTime.month().day().locale(Locale(identifier: "zh_CN"))
    static let log = Policy.logger

    static func destination(_ url: URL) -> EntryKey? {
        guard url.scheme == scheme, url.host == host, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count == 3,
              let library = UUID(uuidString: url.pathComponents[1]),
              let document = UUID(uuidString: url.pathComponents[2]) else { return nil }
        return EntryKey(library: library, document: document)
    }
}

enum Ink {
    private static let mistAccent: (light: UInt32, dark: UInt32) = (0x10605E, 0x8BDBCD)
    private static let mistSelection: (light: UInt32, dark: UInt32) = (0xD6ECE8, 0x244B48)
    static let primary = Color(PaperSwatch(0x173035, 0xE1EAE9, plain: (0x1D1D20, 0xF0F0F1)))
    static let secondary = Color(PaperSwatch(0x526563, 0xA8BFBE, plain: (0x606369, 0xB3B7BE)))
    static let accent = Color(PaperSwatch(mistAccent.light, mistAccent.dark, plain: (0x1756AD, 0xAECFFF)))
    static let selected = Color(PaperSwatch(mistSelection.light, mistSelection.dark, plain: (0xDEEBFF, 0x203D63)))
    // Completed tasks retain their own color so they stay distinct from in-progress tasks.
    static let completion = Color(PaperSwatch(mistAccent.light, mistAccent.dark, plain: (0x0D6961, 0x80D7C7)))
    static let completionTrack = Color(PaperSwatch(mistSelection.light, mistSelection.dark, plain: (0xE7F0FA, 0x283F51)))
    static let sheet = Color(PaperSwatch(0xFFFFFF, 0x122023, plain: (0xFFFFFF, 0x191A1D)))
    static let paper = Color(PaperSwatch(0xF8FAFA, 0x162529, plain: (0xFFFFFF, 0x191A1D)))
    static let chrome = Color(PaperSwatch(0xF4F8F8, 0x19292D, plain: (0xFFFFFF, 0x1E1F22)))
    static let sidebar = Color(PaperSwatch(0xEAF2F1, 0x203237, plain: (0xFAFAFB, 0x222327)))
    static let edge = Color(PaperSwatch(0xD8E3E1, 0x334748, plain: (0xE5E6E9, 0x393A40)))
    static let wash = Color(PaperSwatch(0xDCE8E7, 0x304346, plain: (0xF4F5F7, 0x2D3035)))

    static func resolve(_ color: Color, style: PaperStyle, scheme: ColorScheme) -> Color.Resolved {
        var environment = EnvironmentValues()
        environment.paperStyle = style
        environment.colorScheme = scheme
        return color.resolve(in: environment)
    }

    // NSTextView has no SwiftUI environment. Bind the chosen palette, resolving
    // system light/dark changes lazily without replacing attributed text.
    static func native(_ color: Color, style: PaperStyle) -> NSColor {
        guard style == .plain else { return NSColor(color) }
        return NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = resolve(color, style: style, scheme: dark ? .dark : .light)
            return NSColor(srgbRed: CGFloat(rgb.red), green: CGFloat(rgb.green),
                           blue: CGFloat(rgb.blue), alpha: CGFloat(rgb.opacity))
        }
    }
}

enum ControlLayout {
    static let width: CGFloat = 30
    static let height: CGFloat = 28
    static let radius: CGFloat = 6
    static let iconSize: CGFloat = 14
    static let disabledOpacity = 0.46
    static let pressedOpacity = 0.75
    static let emptyIconSize: CGFloat = 25
    static let emptyIconFrame: CGFloat = 48
    static let emptyInset: CGFloat = 18
    static let detailWidth: CGFloat = 372
}

extension View {
    /// Size the native segments themselves so their visible and clickable bounds agree.
    func navigationSegments() -> some View {
        pickerStyle(.segmented).labelsHidden().controlSize(.large)
    }

    /// Apply inside the button label, before SwiftUI computes the hit region.
    func navigationTarget() -> some View {
        frame(minWidth: ControlLayout.height, minHeight: ControlLayout.height)
            .contentShape(Rectangle())
    }

    func mistSheet() -> some View {
        background(Ink.chrome).paperTint()
    }

    func mistPrimaryAction() -> some View {
        modifier(PaperProminent(tinted: true))
    }
}

/// Press feedback must not change the size or the hit area of icon-only
/// controls. In particular, pointer hover is not keyboard selection.
struct NavigationPressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(!enabled ? ControlLayout.disabledOpacity : configuration.isPressed ? ControlLayout.pressedOpacity : 1)
            .background(enabled && configuration.isPressed ? Ink.selected : .clear,
                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var active = false
    let command: () -> Void
    @UIState private var hover = false
    @Environment(\.isEnabled) private var enabled

    init(_ symbol: String, _ label: String, active: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.active = active
        self.command = action
    }

    var body: some View {
        Button(action: command) {
            let highlighted = enabled && hover
            Image(systemName: symbol).font(.system(size: ControlLayout.iconSize))
                .foregroundStyle(active || highlighted ? Ink.accent : Ink.secondary)
                .frame(width: ControlLayout.width, height: ControlLayout.height).contentShape(Rectangle())
                .background(active ? Ink.selected : (highlighted ? Ink.wash : .clear),
                            in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
        .buttonStyle(NavigationPressStyle()).help(label).accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hover = $0 }
    }
}

struct BlankState: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: MistLayout.gap) {
            Image(systemName: symbol).font(.system(size: ControlLayout.emptyIconSize, weight: .light))
                .foregroundStyle(Ink.accent)
                .frame(width: ControlLayout.emptyIconFrame, height: ControlLayout.emptyIconFrame)
                .background(Ink.selected, in: Circle()).accessibilityHidden(true)
                .padding(.bottom, MistLayout.verticalInset)
            Text(title).font(.headline).foregroundStyle(Ink.primary)
            Text(detail).foregroundStyle(Ink.secondary).font(.callout)
                .frame(maxWidth: ControlLayout.detailWidth).help(detail)
        }
        .multilineTextAlignment(.center).padding(ControlLayout.emptyInset)
    }
}

// Use the property wrapper on both the command-line SDK and Xcode toolchains.
typealias UIState<T> = SwiftUI.State<T>
typealias Document = IsleCore.Document
