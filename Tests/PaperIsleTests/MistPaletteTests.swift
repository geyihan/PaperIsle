import SwiftUI
import Testing
@testable import PaperIsle

@Suite("雾青与简白配色")
@MainActor
struct MistPaletteTests {
    private enum SelectionFixture {
        static let light = (foreground: UInt32(0x1756AD), background: UInt32(0xDEEBFF))
        static let dark = (foreground: UInt32(0xAECFFF), background: UInt32(0x203D63))
    }

    @Test("简白导航在深浅色下采用选定的蓝色，雾青保留旧配色")
    func navigationPalette() {
        for scheme in [ColorScheme.light, .dark] {
            var env = EnvironmentValues()
            env.colorScheme = scheme
            env.paperStyle = .plain
            let expected = scheme == .light ? SelectionFixture.light : SelectionFixture.dark
            func rgb(_ color: Color) -> UInt32 {
                let value = color.resolve(in: env)
                let scale = Float(UInt8.max)
                return [value.red, value.green, value.blue].reduce(UInt32.zero) { code, channel in
                    (code << UInt8.bitWidth) | UInt32((min(1, max(0, channel)) * scale).rounded())
                }
            }
            #expect(rgb(Ink.accent) == expected.foreground)
            #expect(rgb(Ink.selected) == expected.background)
            #expect(rgb(Ink.accent) != rgb(Ink.completion))
            #expect(rgb(Ink.accent) != rgb(Ink.primary))
            env.paperStyle = .mist
            #expect(rgb(Ink.accent) == rgb(Ink.completion))
            #expect(rgb(Ink.selected) == rgb(Ink.completionTrack))
        }
    }

    // WCAG 2.2 relative luminance for opaque sRGB surfaces. Actual glass depends
    // on the background and is checked separately in the rendered window.
    private enum Contrast {
        static let ordinary = 4.5, reading = 7.0
        static let offset = 0.05

        static func linear(_ value: CGFloat) -> Double {
            let channel = Double(value)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }

        static func luminance(_ color: NSColor) -> Double {
            0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }

        static func ratio(_ a: Double, _ b: Double) -> Double {
            (max(a, b) + offset) / (min(a, b) + offset)
        }
    }

    private func brightness(_ color: Color, in appearance: NSAppearance, style: PaperStyle) throws -> Double {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = Ink.native(color, style: style).usingColorSpace(.sRGB)
        }
        let rgb = try #require(resolved)
        #expect(rgb.alphaComponent == 1)
        return Contrast.luminance(rgb)
    }

    @Test("纸面在切换系统外观后保留正文对比度，并反转明暗关系", arguments: PaperStyle.allCases)
    func readingSurface(_ style: PaperStyle) throws {
        for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true),
                             (.accessibilityHighContrastAqua, false), (.accessibilityHighContrastDarkAqua, true)] {
            let appearance = try #require(NSAppearance(named: name))
            let paper = try brightness(Ink.paper, in: appearance, style: style)
            let text = try brightness(Ink.primary, in: appearance, style: style)
            #expect((text > paper) == dark)
            #expect(Contrast.ratio(text, paper) >= Contrast.reading)
        }
    }

    @Test("侧栏、面板、悬停和选中状态的正文、辅助字与强调色", arguments: PaperStyle.allCases)
    func navigationAndPanels(_ style: PaperStyle) throws {
        let backgrounds = [("sheet", Ink.sheet), ("paper", Ink.paper), ("chrome", Ink.chrome),
                           ("sidebar", Ink.sidebar), ("wash", Ink.wash), ("selected", Ink.selected)]
        let foregrounds = [("primary", Ink.primary), ("secondary", Ink.secondary), ("accent", Ink.accent),
                           ("completion", Ink.completion)]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            for (surface, background) in backgrounds {
                let base = try brightness(background, in: appearance, style: style)
                for (role, foreground) in foregrounds {
                    let text = try brightness(foreground, in: appearance, style: style)
                    let ratio = Contrast.ratio(base, text)
                    #expect(ratio >= Contrast.ordinary, "\(name.rawValue) · \(role) / \(surface)")
                }
            }
        }
    }
}
