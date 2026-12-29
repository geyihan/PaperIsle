import AppKit
import SwiftUI
import IsleCore

enum PlaceIconTarget: Hashable, Codable, Sendable {
    case place(Scope)
    case sidebar(SidebarIcon)
}

/// Recent documents and all documents share a browsing scope, but not an icon.
enum SidebarIcon: String, Codable, CaseIterable, Sendable {
    case all, recent, saved, plans, taskBoard, quadrants, today, more, drafts, clippings, templates, updates, publications
    // Keep old per-place customization decodable without adding a navigation destination.
    case legacyChecklist = "checklist"

    var item: (title: String, symbol: String) {
        switch self {
        case .all: ("全部文档", "doc.on.doc")
        case .recent: ("最近访问", "clock")
        case .saved: ("我的收藏", "bookmark")
        case .plans: (PlanPolicy.groupLabel, PlanPolicy.symbol)
        case .taskBoard: (TaskBoardUI.title, TaskBoardUI.icon)
        case .quadrants: (PlanQuadrantUI.title, PlanQuadrantUI.icon)
        case .today: (OmniTodayUI.shortTitle, OmniTodayUI.icon)
        case .legacyChecklist: ("旧版文档待办", Workbench.checklistSymbol)
        case .more: (PlainSidebarLayout.more, PlainSidebarLayout.moreSymbol)
        case .drafts: (SidebarAction.drafts, SidebarAction.draftIcon)
        case .clippings: ("我的摘录", "highlighter")
        case .templates: ("模板中心", "doc.on.clipboard")
        case .updates: (SidebarAction.updates, SidebarAction.updateIcon)
        case .publications: ("我的发布", "folder.badge.person.crop")
        }
    }
}

enum PlaceIconCatalog {
    static let smart = "line.3.horizontal.decrease.circle"
    static let symbols: [(name: String, label: String)] = [
        ("folder", "文件夹"), ("folder.fill", "实心文件夹"), ("books.vertical", "书架"), ("book", "书籍"),
        ("book.closed", "笔记本"), ("doc.text", "文稿"), ("doc.on.doc", "文档"), ("tray", "收件箱"),
        ("archivebox", "归档"), ("shippingbox", "资料箱"), ("bookmark", "书签"), ("tag", "标签"),
        ("star", "星标"), ("heart", "喜爱"), ("flag", "旗帜"), ("pin", "图钉"),
        ("lightbulb", "灵感"), ("pencil", "铅笔"), ("highlighter", "荧光笔"), ("square.and.pencil", "写作"),
        ("graduationcap", "学习"), ("brain", "思考"), ("magnifyingglass", "研究"), ("puzzlepiece", "拼图"),
        ("briefcase", "工作"), ("person.2", "团队"), ("building.2", "公司"), ("chart.bar", "报表"),
        ("calendar", "日历"), ("clock", "时钟"), ("checklist", "清单"), ("checkmark.circle", "完成"),
        ("target", "目标"), ("chart.pie", "统计"), ("creditcard", "财务"), ("lock", "私密"),
        ("chevron.left.forwardslash.chevron.right", "代码"), ("terminal", "终端"), ("swift", "Swift"), ("laptopcomputer", "电脑"),
        ("server.rack", "服务器"), ("cpu", "芯片"), ("network", "网络"), ("globe", "地球"),
        ("cloud", "云端"), ("wrench.and.screwdriver", "工具"), ("gearshape", "设置"), ("bolt", "闪电"),
        ("house", "家"), ("leaf", "植物"), ("sun.max", "太阳"), ("moon", "月亮"),
        ("airplane", "旅行"), ("map", "地图"), ("camera", "相机"), ("photo", "照片"),
        ("paintpalette", "绘画"), ("music.note", "音乐"), ("film", "影片"), ("gamecontroller", "游戏")
    ]
    static let names = Set(symbols.map(\.name))
    @MainActor static let available = symbols.filter {
        NSImage(systemSymbolName: $0.name, accessibilityDescription: nil) != nil
    }
    @MainActor static let supported = Set(available.map(\.name))
    static let colors: [(name: String, hex: String)] = [
        ("红色", "#FF3B30"), ("橙色", "#FF9500"), ("黄色", "#FFCC00"), ("绿色", "#34C759"),
        ("薄荷绿", "#00C7BE"), ("青色", "#30B0C7"), ("蓝色", "#007AFF"), ("靛蓝", "#5856D6"),
        ("紫色", "#AF52DE"), ("粉色", "#FF2D55"), ("棕色", "#A2845E"), ("灰色", "#8E8E93")
    ]
}

/// Stored colors are opaque, device-independent sRGB, always #RRGGBB.
/// Constrain the input before converting, including pasted Unicode strings.
struct PlaceRGB: Hashable, Sendable {
    private enum Format {
        static let prefix = "#", channel = "%02X", digits = 6, radix = 16
        static let maxInput = digits + prefix.utf8.count
        static let scale = Double(UInt8.max), unit = 1.0
        static let greenShift = UInt8.bitWidth, redShift = UInt16.bitWidth
        static let redWeight = 0.2126, greenWeight = 0.7152, blueWeight = 0.0722
        static let darkMarkThreshold = 0.48
    }

    let red: UInt8, green: UInt8, blue: UInt8

    init?(_ input: String) {
        guard input.utf8.count <= Format.maxInput else { return nil }
        let digits = input.hasPrefix(Format.prefix) ? input.dropFirst() : input[...]
        guard digits.utf8.count == Format.digits, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let rgb = UInt32(digits, radix: Format.radix) else { return nil }
        red = UInt8(truncatingIfNeeded: rgb >> Format.redShift)
        green = UInt8(truncatingIfNeeded: rgb >> Format.greenShift)
        blue = UInt8(truncatingIfNeeded: rgb)
    }

    @MainActor init?(color: Color) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func component(_ value: CGFloat) -> UInt8? {
            guard value.isFinite else { return nil }
            return UInt8((max(.zero, min(Format.unit, Double(value))) * Format.scale).rounded())
        }
        guard let r = component(rgb.redComponent), let g = component(rgb.greenComponent),
              let b = component(rgb.blueComponent) else { return nil }
        red = r
        green = g
        blue = b
    }

    var hex: String {
        Format.prefix + [red, green, blue].map { String(format: Format.channel, $0) }.joined()
    }
    var color: Color {
        Color(.sRGB, red: Double(red) / Format.scale, green: Double(green) / Format.scale, blue: Double(blue) / Format.scale)
    }
    var brightness: Double {
        (Double(red) * Format.redWeight + Double(green) * Format.greenWeight + Double(blue) * Format.blueWeight) / Format.scale
    }
    var mark: Color { brightness > Format.darkMarkThreshold ? .black : .white }
}

/// Keep the original swatch on the card. Small standalone symbols must
/// remain distinguishable on a white or black sidebar after a theme change.
private struct PlaceSymbolTint: ShapeStyle, Hashable {
    private enum Contrast {
        static let darkFloor = 0.48, lightCeiling = 0.65, unit = 1.0
    }
    let rgb: PlaceRGB

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let brightness = rgb.brightness
        func adjusted(_ component: UInt8) -> Float {
            let value = Double(component) / Double(UInt8.max)
            if environment.colorScheme == .dark, brightness < Contrast.darkFloor {
                let fraction = (Contrast.darkFloor - brightness) / (Contrast.unit - brightness)
                return Float(value + (Contrast.unit - value) * fraction)
            }
            if environment.colorScheme == .light, brightness > Contrast.lightCeiling {
                return Float(value * Contrast.lightCeiling / brightness)
            }
            return Float(value)
        }
        return Color.Resolved(red: adjusted(rgb.red), green: adjusted(rgb.green), blue: adjusted(rgb.blue))
    }
}

struct PlaceIconStyle: Codable, Equatable, Sendable {
    var symbol: String?
    var hex: String?

    var isEmpty: Bool { symbol == nil && hex == nil }
    var isValid: Bool {
        (symbol.map(PlaceIconCatalog.names.contains) ?? true) && (hex.map { PlaceRGB($0)?.hex == $0 } ?? true)
    }
}

struct PlaceIconDisplay {
    let symbol: String
    let tint: Color
    let fill: Color
    let mark: Color
    let hasCustomSymbol: Bool
    let hasCustomTint: Bool

    @MainActor init(_ style: PlaceIconStyle, defaultSymbol: String, defaultTint: Color) {
        let selected = style.symbol.flatMap { name in
            PlaceIconCatalog.supported.contains(name) ? name : nil
        }
        let rgb = style.hex.flatMap(PlaceRGB.init)
        symbol = selected ?? defaultSymbol
        tint = rgb.map { Color(PlaceSymbolTint(rgb: $0)) } ?? defaultTint
        fill = rgb?.color ?? defaultTint
        mark = rgb?.mark ?? .white
        hasCustomSymbol = selected != nil
        hasCustomTint = rgb != nil
    }
}

extension AccessMode {
    var placeSymbol: String {
        switch self {
        case .local: "book.closed"
        case .editor: "books.vertical"
        case .readOnly: "lock"
        case .example: "book"
        }
    }
}

extension Workspace {
    func navigationIcon(_ icon: SidebarIcon, active: Bool = false) -> PlaceIconDisplay {
        PlaceIconDisplay(local.placeIcon(in: .sidebar(icon)), defaultSymbol: icon.item.symbol,
                         defaultTint: active ? Ink.accent : Ink.secondary)
    }

    func placeIcon(_ scope: Scope, defaultSymbol: String, defaultTint: Color) -> PlaceIconDisplay {
        PlaceIconDisplay(local.placeIcon(in: scope), defaultSymbol: defaultSymbol, defaultTint: defaultTint)
    }
}
