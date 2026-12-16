import AppKit
import Testing
@testable import PaperIsle

@Suite("文档主题")
@MainActor
struct DocumentThemeTests {
    @Test("跟随界面保留动态配色，五套文档主题有独立持久化标识")
    func catalog() throws {
        let themes = DocumentTheme.allCases
        #expect(themes == [.standard, .oneLight, .oneDark, .mdmdtLight, .mdmdtDark, .cherry])
        #expect(DocumentTheme.standard.palette == nil)
        #expect(Set(themes.map(\.title)).count == themes.count)
        #expect(themes.filter { $0.palette?.isDark == true } == [.oneDark, .mdmdtDark])
        let data = try JSONEncoder().encode(themes)
        #expect(try JSONDecoder().decode([DocumentTheme].self, from: data) == themes)
        #expect(DocumentTheme(rawValue: "") == nil)
        #expect(DocumentTheme(rawValue: "unknown") == nil)
    }

    @Test("字号采用正文基准，各级装饰与居中规则保持一致")
    func headings() throws {
        let depths = 1...ReadingPolicy.maxHeadingDepth
        for theme in DocumentTheme.allCases where theme != .standard {
            let palette = try #require(theme.palette)
            let scales = depths.map(palette.headingScale)
            let decorations = depths.map(palette.decoration)
            let centered = depths.filter(palette.centersHeading)
            switch theme {
            case .oneLight, .oneDark:
                #expect(scales == [2, 1.6, 1.3, 1.15, 1.05, 1])
                #expect(decorations == [.none, .underline, .stripe, .none, .none, .none])
                #expect(centered == [1])
                let base = CGFloat(ReadingSize.regular.rawValue)
                #expect(!palette.font(size: base, strong: false, serif: false).isFixedPitch)
                #expect(!palette.headingFont(size: base, depth: 1, serif: false).isFixedPitch)
            case .mdmdtLight, .mdmdtDark:
                #expect(scales == [2, 1.75, 1.5, 1.25, 1.125, 1])
                #expect(decorations == [.underline, .none, .none, .none, .none, .none])
                #expect(centered.isEmpty)
            case .cherry:
                #expect(scales == [1.8, 1.4, 1.3, 1.15, 1.1, 1.1])
                #expect(decorations == [.shortRule, .banner, .stripe, .none, .none, .none])
                #expect(centered == [1])
            case .standard: continue
            }
            #expect(palette.gradient.isEmpty == (theme != .cherry))
            #expect((palette.quoteRule == nil) == (theme == .cherry))
            for readingSize in ReadingSize.allCases {
                let size = CGFloat(readingSize.rawValue)
                for depth in depths {
                    let font = palette.headingFont(size: size, depth: depth, serif: false)
                    #expect(abs(font.pointSize - size * palette.headingScale(depth)) < 0.01)
                }
            }
        }
    }

    @Test("非法层级不索引标题数组，异常字号回退到常规字号，宋体开关优先")
    func fallback() throws {
        let regular = CGFloat(ReadingSize.regular.rawValue)
        for palette in DocumentTheme.allCases.compactMap(\.palette) {
            for depth in [Int.min, -1, 0, ReadingPolicy.maxHeadingDepth + 1, Int.max] {
                #expect(palette.headingScale(depth) == 1)
                #expect(palette.decoration(depth) == .none)
                #expect(!palette.centersHeading(depth))
            }
            for size in [CGFloat.nan, .infinity, -.infinity, -.greatestFiniteMagnitude, 0, .greatestFiniteMagnitude] {
                #expect(palette.font(size: size, strong: false, serif: false).pointSize == regular)
                let heading = palette.headingFont(size: size, depth: 1, serif: true)
                #expect(abs(heading.pointSize - regular * palette.headingScale(1)) < 0.01)
            }
            if let song = NSFont(name: "Songti SC", size: regular) {
                let serif = palette.font(size: regular, strong: false, serif: true)
                #expect(serif.familyName == song.familyName)
            }
        }
    }

    private enum Contrast {
        static let reading = 7.0, ordinary = 4.5, offset = 0.05

        // Relative luminance of opaque sRGB text and surfaces.
        static func luminance(_ color: NSColor) throws -> Double {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            #expect(rgb.alphaComponent == 1)
            func linear(_ component: CGFloat) -> Double {
                let x = Double(component)
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }

        static func ratio(_ a: NSColor, _ b: NSColor) throws -> Double {
            let x = try luminance(a), y = try luminance(b)
            return (max(x, y) + offset) / (min(x, y) + offset)
        }
    }

    @Test("纸面、引用、代码、选区和樱红渐变均保持文字对比度")
    func contrast() throws {
        for theme in DocumentTheme.allCases where theme != .standard {
            let p = try #require(theme.palette)
            let body = try Contrast.luminance(p.body), canvas = try Contrast.luminance(p.canvas)
            #expect((body > canvas) == p.isDark)
            #expect(try Contrast.ratio(p.body, p.canvas) >= Contrast.reading)
            let pairs = [(p.secondary, p.canvas), (p.heading, p.canvas), (p.accent, p.canvas),
                         (p.link, p.canvas), (p.emphasis, p.canvas), (p.link, p.quoteBackground),
                         (p.emphasis, p.quoteBackground), (p.quote, p.quoteBackground),
                         (p.code, p.codeBackground), (p.inlineCode, p.inlineBackground),
                         (p.selectionText, p.selection)]
            for (ink, surface) in pairs {
                #expect(try Contrast.ratio(ink, surface) >= Contrast.ordinary, "\(theme.title) \(ink) / \(surface)")
            }
            for color in p.gradient {
                #expect(try Contrast.ratio(.white, color) >= Contrast.ordinary)
            }
        }
    }
}
