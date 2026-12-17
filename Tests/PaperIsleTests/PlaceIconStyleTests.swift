import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("图标与颜色的预览和输入")
struct PlaceIconStyleTests {
    private enum Sample {
        static let blue = "#007AFF", green = "#00FF00", white = "#FFFFFF", black = "#000000"
        static let symbol = "star", unsupported = "unknown.symbol"
        static let badColors = ["", " ", "#", "#FFF", "#00112200", "007AF", "1234567", "00000G", "ＦＦＦＦＦＦ",
                                "#12345\n", "0x007AFF", "++0022", "#+00002", "00\u{0}001"]
        static let maximumDistance: Float = 0.01
        static let minimumLightDifference: Float = 0.3
    }
    private typealias S = Sample

    @Test("标准色和系统色往返保留 sRGB 三通道，不会出现半透明或丢失前导零")
    func palette() throws {
        let swatches = PlaceIconCatalog.colors.map(\.hex)
        #expect(Set(swatches).count == swatches.count)
        for hex in swatches + [S.black, S.white, S.green] {
            let rgb = try #require(PlaceRGB(hex))
            #expect(rgb.hex == hex)
            #expect(PlaceRGB(color: rgb.color) == rgb)
            #expect(PlaceRGB(hex.lowercased()) == rgb)
            #expect(PlaceRGB(String(hex.dropFirst())) == rgb)
        }
        #expect(PlaceRGB(S.black)?.mark == .white)
        #expect(PlaceRGB(S.white)?.mark == .black)
    }

    @Test("只接受六位十六进制，输入过程中不提交残缺或超长的色值")
    func validation() {
        for hex in S.badColors {
            #expect(PlaceRGB(hex) == nil)
            #expect(!PlaceIconStyle(hex: hex).isValid)
        }
        var draft = PlaceIconDraft(PlaceIconStyle(symbol: S.symbol, hex: S.green))
        draft.enter(String(repeating: S.blue, count: PlaceIconUI.maxInputBytes))
        #expect(draft.invalid && draft.style == nil)
        draft.enter("#123")
        #expect(draft.invalid && draft.style == nil)
        draft.enter(" 007aFf ")
        #expect(draft.style == PlaceIconStyle(symbol: S.symbol, hex: S.blue))
        draft.enter("")
        #expect(draft.style == PlaceIconStyle(symbol: S.symbol))
        draft.enter(S.green)
        draft.symbol = nil
        #expect(draft.style == PlaceIconStyle(hex: S.green))
        draft = PlaceIconDraft()
        #expect(draft.style?.isEmpty == true)
    }

    @Test("原生图标可用且无重名，目录或快捷入口使用系统未提供的符号时回到默认图标")
    func symbols() {
        let symbols = PlaceIconCatalog.symbols
        #expect(PlaceIconCatalog.names.count == symbols.count)
        #expect(PlaceIconCatalog.supported == PlaceIconCatalog.names)
        #expect(symbols.allSatisfy { !$0.label.isEmpty })
        for icon in SidebarIcon.allCases {
            #expect(!icon.item.title.isEmpty)
            #expect(NSImage(systemSymbolName: icon.item.symbol, accessibilityDescription: nil) != nil)
        }
        let invalid = PlaceIconStyle(symbol: S.unsupported)
        #expect(!invalid.isValid)
        let fallback = PlaceIconDisplay(invalid, defaultSymbol: S.symbol, defaultTint: .purple)
        #expect(!fallback.hasCustomSymbol && fallback.symbol == S.symbol)
    }

    @Test("只选图标保留原配色，只选颜色保留原图标，极端色在明暗模式保持可辨识")
    func independentProperties() throws {
        let base = AccessMode.editor.placeSymbol
        let onlySymbol = PlaceIconDisplay(PlaceIconStyle(symbol: S.symbol), defaultSymbol: base, defaultTint: .purple)
        #expect(onlySymbol.hasCustomSymbol && !onlySymbol.hasCustomTint)
        #expect(onlySymbol.symbol == S.symbol && onlySymbol.tint == .purple)
        for style in PaperStyle.allCases {
            for (hex, scheme) in [(S.white, ColorScheme.light), (S.black, ColorScheme.dark)] {
                let onlyColor = PlaceIconDisplay(PlaceIconStyle(hex: hex), defaultSymbol: base, defaultTint: .purple)
                #expect(!onlyColor.hasCustomSymbol && onlyColor.hasCustomTint && onlyColor.symbol == base)
                #expect(PlaceRGB(color: onlyColor.fill)?.hex == hex)
                let fill = Ink.resolve(onlyColor.fill, style: style, scheme: scheme)
                let visible = Ink.resolve(onlyColor.tint, style: style, scheme: scheme)
                #expect(abs(fill.red - visible.red) > S.minimumLightDifference)
                #expect(abs(visible.green - visible.red) < S.maximumDistance)
                #expect(abs(visible.blue - visible.red) < S.maximumDistance)
            }
        }
    }
}
