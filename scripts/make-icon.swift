// Draws RateMatch's app icon: one sine wave, sampled sparsely before the track boundary and densely after
// it (the ratio of 44.1 to 96 kHz), on a dark rounded square in the macOS icon grid.
//
//   swift scripts/make-icon.swift Resources/AppIcon.iconset
//   iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
//
// Sizes of 64 px and below are drawn with fewer, heavier samples so they stay readable.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The macOS icon shape: a superellipse, close to Apple's continuous-corner square.
func iconShape(_ rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 1440
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let p = CGPoint(x: rect.midX + a * copysign(pow(abs(c), 2 / n), c),
                        y: rect.midY + b * copysign(pow(abs(s), 2 / n), s))
        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    path.closeSubpath()
    return path
}

struct Detail {
    var leftSpacing: CGFloat     // in plot widths
    var rightSpacing: CGFloat
    var leftWidth: CGFloat       // stem widths, in 1024-canvas units
    var rightWidth: CGFloat
    var leftDot: CGFloat         // tip radii
    var rightDot: CGFloat
    var showCurve: Bool
    var dashedBoundary: Bool
    var glow: CGFloat

    static let full = Detail(leftSpacing: 0.072, rightSpacing: 0.04, leftWidth: 15, rightWidth: 9,
                             leftDot: 19, rightDot: 10.5, showCurve: true, dashedBoundary: true, glow: 20)
    static let small = Detail(leftSpacing: 0.12, rightSpacing: 0.065, leftWidth: 40, rightWidth: 26,
                              leftDot: 0, rightDot: 0, showCurve: false, dashedBoundary: false, glow: 0)
    static let tiny = Detail(leftSpacing: 0.18, rightSpacing: 0.104, leftWidth: 64, rightWidth: 46,
                             leftDot: 0, rightDot: 0, showCurve: false, dashedBoundary: false, glow: 0)
}

func drawIcon(_ ctx: CGContext, _ d: Detail) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = iconShape(body)

    // Shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.38))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x10132A))
    ctx.fillPath()
    ctx.restoreGState()

    // Body: a deep navy gradient with a soft glow behind the plot.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let background = CGGradient(colorsSpace: space, colors: [color(0x262C5C), color(0x0B0D1C)] as CFArray,
                                locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    let glow = CGGradient(colorsSpace: space, colors: [color(0x4A5BFF, 0.30), color(0x4A5BFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 560, y: 540), startRadius: 0,
                           endCenter: CGPoint(x: 560, y: 540), endRadius: 470, options: [])
    // A faint light edge at the top.
    let sheen = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 700), options: [])
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0xFFFFFF, 0.10))
    ctx.setLineWidth(3)
    ctx.strokePath()
    ctx.restoreGState()

    // The plot.
    let left: CGFloat = 196, right: CGFloat = 828, baseline: CGFloat = 512, amplitude: CGFloat = 236
    let boundary: CGFloat = 0.36   // last sparse sample; the boundary line and dense samples follow
    func x(_ u: CGFloat) -> CGFloat { left + u * (right - left) }
    func y(_ u: CGFloat) -> CGFloat { baseline + amplitude * sin(2 * .pi * (1.25 * u + 0.14)) }

    ctx.setLineCap(.round)
    ctx.setStrokeColor(color(0xFFFFFF, 0.13))
    ctx.setLineWidth(d.showCurve ? 4 : 10)
    ctx.move(to: CGPoint(x: left - 20, y: baseline))
    ctx.addLine(to: CGPoint(x: right + 20, y: baseline))
    ctx.strokePath()

    if d.showCurve {
        ctx.setStrokeColor(color(0xFFFFFF, 0.20))
        ctx.setLineWidth(5)
        for i in 0...400 {
            let u = CGFloat(i) / 400
            if i == 0 { ctx.move(to: CGPoint(x: x(u), y: y(u))) } else { ctx.addLine(to: CGPoint(x: x(u), y: y(u))) }
        }
        ctx.strokePath()
    }

    // The track boundary, where the rate changes.
    let bx = x(boundary + 0.06)
    ctx.saveGState()
    ctx.setStrokeColor(color(0xFFFFFF, d.dashedBoundary ? 0.42 : 0.30))
    ctx.setLineWidth(d.dashedBoundary ? 5 : 14)
    if d.dashedBoundary { ctx.setLineDash(phase: 0, lengths: [22, 16]) }
    ctx.move(to: CGPoint(x: bx, y: baseline - 300))
    ctx.addLine(to: CGPoint(x: bx, y: baseline + 300))
    ctx.strokePath()
    ctx.restoreGState()

    func stems(from u0: CGFloat, to u1: CGFloat, spacing: CGFloat, width: CGFloat, dot: CGFloat,
               colors: (UInt32, UInt32)) {
        var u = u0
        var points: [CGFloat] = []
        while u <= u1 + 1e-6 { points.append(u); u += spacing }
        for (i, u) in points.enumerated() {
            let t = points.count > 1 ? CGFloat(i) / CGFloat(points.count - 1) : 0
            let c = mix(colors.0, colors.1, t)
            ctx.saveGState()
            if d.glow > 0 { ctx.setShadow(offset: .zero, blur: d.glow, color: c.copy(alpha: 0.55)) }
            ctx.setStrokeColor(c)
            ctx.setFillColor(c)
            ctx.setLineWidth(width)
            ctx.move(to: CGPoint(x: x(u), y: baseline))
            ctx.addLine(to: CGPoint(x: x(u), y: y(u)))
            ctx.strokePath()
            if dot > 0 {
                ctx.fillEllipse(in: CGRect(x: x(u) - dot, y: y(u) - dot, width: 2 * dot, height: 2 * dot))
            }
            ctx.restoreGState()
        }
    }

    // Before the boundary: sparse samples in cool cyan. After it: dense samples in warm amber.
    stems(from: 0, to: boundary, spacing: d.leftSpacing, width: d.leftWidth, dot: d.leftDot,
          colors: (0x46C8FF, 0x6FE3FF))
    let start = boundary + 0.12
    stems(from: start, to: 1, spacing: (1 - start) / ((1 - start) / d.rightSpacing).rounded(), width: d.rightWidth,
          dot: d.rightDot, colors: (0xFFC54D, 0xFF7A59))
}

func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> CGColor {
    func ch(_ v: UInt32, _ s: UInt32) -> CGFloat { CGFloat((v >> s) & 0xFF) / 255 }
    return CGColor(srgbRed: ch(a, 16) + (ch(b, 16) - ch(a, 16)) * t, green: ch(a, 8) + (ch(b, 8) - ch(a, 8)) * t,
                   blue: ch(a, 0) + (ch(b, 0) - ch(a, 0)) * t, alpha: 1)
}

func render(_ pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    let scale = CGFloat(pixels) / 1024
    ctx.scaleBy(x: scale, y: scale)
    drawIcon(ctx, pixels <= 32 ? .tiny : pixels <= 64 ? .small : .full)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

let args = CommandLine.arguments
let out = URL(fileURLWithPath: args.count > 1 ? args[1] : "Resources/AppIcon.iconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (points, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for s in scales {
        let name = "icon_\(points)x\(points)" + (s == 2 ? "@2x" : "") + ".png"
        writePNG(render(points * s), to: out.appendingPathComponent(name))
    }
}
print("Wrote \(out.path)")
