import SwiftUI

/// Fixed artwork coordinates keep the same peaks in place during live window resizing.
struct MistCoast: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private enum Layout {
        static let artwork = CGRect(x: 0, y: 0, width: 1024, height: 164)
        static let skyEnd = CGPoint(x: 0, y: artwork.height * 0.58)
        static let glow = CGPoint(x: artwork.width * 0.48, y: artwork.height * 0.68)
        static let radius = artwork.width * 0.53
        static let inkStart = CGPoint(x: 0, y: artwork.height * 0.12)
        static let inkEnd = CGPoint(x: 0, y: artwork.height * 0.76)
        static let fade = Gradient(stops: [
            .init(color: .black, location: 0.30),
            .init(color: .black.opacity(0.30), location: 0.60),
            .init(color: .clear, location: 0.90)
        ])
        static let opacity = 0.86, quietOpacity = 0.25
    }

    private struct Palette {
        let sky: Color, haze: Color, ink: Color, glow: Color

        static let light = Palette(sky: 0xC7E2E8, haze: 0xF3F9F7, ink: 0x276475, glow: 0xFAFDFB, light: 0.87)
        static let dark = Palette(sky: 0x213941, haze: 0x395B63, ink: 0x0C2228, glow: 0x669FAB, light: 0.20)

        private init(sky: UInt32, haze: UInt32, ink: UInt32, glow: UInt32, light: Double) {
            func rgb(_ value: UInt32) -> Color {
                func channel(_ shift: Int) -> Double {
                    Double(UInt8(truncatingIfNeeded: value >> shift)) / Double(UInt8.max)
                }
                return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0))
            }
            self.sky = rgb(sky)
            self.haze = rgb(haze)
            self.ink = rgb(ink)
            self.glow = rgb(glow).opacity(light)
        }
    }

    /// Sample and store the four contours once. Drawing has constant cost in window width.
    private struct Ridge {
        let path: Path
        let opacity: Double

        private enum Texture {
            static let segments = 2048
            static let seed = 474, multiplier = 16807, modulus = 2147483647
            static let decay = 0.88, roughness = 0.9
            static let swell = (height: 1.2, frequency: 0.11)
            static let ripple = (height: 0.55, frequency: 0.27)
        }

        private init(_ opacity: Double, _ heights: [Double], phase: Double) {
            let frame = Layout.artwork
            var contour = Path()
            contour.move(to: CGPoint(x: frame.minX, y: frame.maxY))
            var seed = Texture.seed + Int(phase)
            var drift = 0.0
            for sample in 0...Texture.segments {
                let fraction = Double(sample) / Double(Texture.segments)
                let x = fraction * frame.width
                let point = fraction * Double(heights.count - 1)
                let index = min(Int(point), heights.count - 2)
                let t = point - Double(index)
                let blend = t * t * (3 - 2 * t)
                let height = heights[index] + blend * (heights[index + 1] - heights[index])
                seed = (seed * Texture.multiplier) % Texture.modulus
                let noise = Double(seed) / Double(Texture.modulus) - 0.5
                drift = drift * Texture.decay + noise * Texture.roughness
                let swell = Texture.swell.height * sin(x * Texture.swell.frequency + phase)
                let ripple = Texture.ripple.height * sin(x * Texture.ripple.frequency)
                contour.addLine(to: CGPoint(x: x, y: height * frame.height + drift + swell + ripple))
            }
            contour.addLine(to: CGPoint(x: frame.maxX, y: frame.maxY))
            contour.closeSubpath()
            self.path = contour
            self.opacity = opacity
        }

        static let layers = [
            Ridge(0.25, [0.29, 0.23, 0.19, 0.27, 0.31, 0.24, 0.32, 0.37, 0.38, 0.33, 0.39, 0.37, 0.42,
                         0.38, 0.36, 0.31, 0.26, 0.30, 0.24, 0.16, 0.21, 0.22, 0.15, 0.24, 0.20], phase: 0),
            Ridge(0.34, [0.17, 0.23, 0.32, 0.25, 0.34, 0.42, 0.45, 0.40, 0.46, 0.49, 0.49, 0.51, 0.52,
                         0.46, 0.44, 0.49, 0.41, 0.36, 0.31, 0.34, 0.29, 0.21, 0.27, 0.15, 0.12], phase: 1),
            Ridge(0.53, [0.29, 0.35, 0.31, 0.39, 0.45, 0.49, 0.55, 0.52, 0.54, 0.57, 0.61, 0.62, 0.63,
                         0.60, 0.54, 0.53, 0.51, 0.45, 0.49, 0.39, 0.40, 0.31, 0.32, 0.29, 0.24], phase: 2),
            Ridge(0.85, [0.38, 0.37, 0.43, 0.45, 0.56, 0.61, 0.65, 0.71, 0.75, 0.77, 0.78, 0.80, 0.80,
                         0.78, 0.74, 0.73, 0.65, 0.61, 0.57, 0.56, 0.46, 0.48, 0.40, 0.33, 0.31], phase: 3)
        ]
    }

    var body: some View {
        let palette = scheme == .dark ? Palette.dark : Palette.light
        Canvas { context, size in
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
            let frame = Layout.artwork
            context.scaleBy(x: size.width / frame.width, y: size.height / frame.height)
            let sky = Path(frame)
            context.fill(sky, with: .linearGradient(Gradient(colors: [palette.sky, palette.haze]),
                                                    startPoint: .zero, endPoint: Layout.skyEnd))
            context.fill(sky, with: .radialGradient(Gradient(colors: [palette.glow, palette.glow.opacity(0)]),
                                                    center: Layout.glow, startRadius: 0, endRadius: Layout.radius))
            let wash = GraphicsContext.Shading.linearGradient(Gradient(colors: [palette.ink, palette.haze]),
                                                              startPoint: Layout.inkStart, endPoint: Layout.inkEnd)
            for layer in Ridge.layers {
                context.opacity = layer.opacity
                context.fill(layer.path, with: wash)
            }
        }
        .mask(LinearGradient(gradient: Layout.fade, startPoint: .top, endPoint: .bottom))
        .opacity(contrast == .increased ? Layout.quietOpacity : Layout.opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
