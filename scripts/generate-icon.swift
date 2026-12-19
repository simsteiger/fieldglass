#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Fieldglass.icns — obsidian glass, three fluorescence rings, optical crosshairs.
// Usage: swift scripts/generate-icon.swift <output.iconset>

let userArgs = Array(CommandLine.arguments.dropFirst())
guard userArgs.count == 1 else {
    fputs("usage: swift scripts/generate-icon.swift <output.iconset>\n", stderr)
    exit(2)
}

let output = URL(fileURLWithPath: userArgs[0])
guard output.lastPathComponent.hasSuffix(".iconset") else {
    fputs("generate-icon: output must end in .iconset\n", stderr)
    exit(2)
}

let images: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

do {
    let fm = FileManager.default
    if fm.fileExists(atPath: output.path) {
        try fm.removeItem(at: output)
    }
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    for (name, pixels) in images {
        let image = try renderIcon(pixels: pixels)
        try writePNG(image, to: output.appendingPathComponent(name))
    }
    print("wrote \(output.path) (\(images.count) images)")
} catch {
    fputs("generate-icon: \(error)\n", stderr)
    exit(1)
}

func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

func hairline(_ proposed: CGFloat) -> CGFloat {
    max(1, proposed.rounded())
}

func squircle(in rect: CGRect) -> CGPath {
    let path = CGMutablePath()
    let n: CGFloat = 5.2
    let exponent = 2 / n
    let cx = rect.midX
    let cy = rect.midY
    let a = rect.width / 2
    let b = rect.height / 2
    let steps = 360
    func point(_ i: Int) -> CGPoint {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let ct = cos(t)
        let st = sin(t)
        return CGPoint(
            x: cx + a * (ct < 0 ? -1 : 1) * pow(abs(ct), exponent),
            y: cy + b * (st < 0 ? -1 : 1) * pow(abs(st), exponent)
        )
    }
    path.move(to: point(0))
    for i in 1...steps { path.addLine(to: point(i)) }
    path.closeSubpath()
    return path
}

func strokeEllipse(
    _ ctx: CGContext, center: CGPoint, radius: CGFloat, width: CGFloat, color: CGColor
) {
    let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    ctx.setStrokeColor(color)
    ctx.setLineWidth(width)
    ctx.strokeEllipse(in: rect)
}

func renderIcon(pixels: Int) throws -> CGImage {
    let s = CGFloat(pixels)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {
        throw NSError(domain: "FieldglassIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "No sRGB color space"])
    }
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: info
    ) else {
        throw NSError(domain: "FieldglassIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create context"])
    }
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let inset = max(0.5, s * 0.006)
    let plate = squircle(in: CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2))
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()

    ctx.setFillColor(srgb(0x0D1119))
    ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))

    if let lift = CGGradient(
        colorsSpace: space,
        colors: [srgb(0x243044), srgb(0x0D1119, 0)] as CFArray,
        locations: [0, 1]
    ) {
        ctx.drawRadialGradient(
            lift,
            startCenter: CGPoint(x: s * 0.38, y: s * 0.72), startRadius: 0,
            endCenter: CGPoint(x: s * 0.48, y: s * 0.55), endRadius: s * 0.72,
            options: []
        )
    }

    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let ring = hairline(s * 0.034)
    let emerald = srgb(0x1EF56B)
    let magenta = srgb(0xFA38C7)
    let cyan = srgb(0x24E0FA)

    ctx.saveGState()
    ctx.setBlendMode(.plusLighter)
    let rings: [(CGPoint, CGFloat, CGColor)] = [
        (CGPoint(x: s * 0.40, y: s * 0.60), s * 0.205, emerald),
        (CGPoint(x: s * 0.62, y: s * 0.40), s * 0.190, magenta),
        (CGPoint(x: s * 0.50, y: s * 0.49), s * 0.150, cyan),
    ]
    for (origin, radius, color) in rings {
        guard let glow = color.copy(alpha: 0.28), let core = color.copy(alpha: 0.92) else { continue }
        strokeEllipse(ctx, center: origin, radius: radius, width: hairline(ring * 2.6), color: glow)
        strokeEllipse(ctx, center: origin, radius: radius, width: ring, color: core)
    }
    ctx.restoreGState()

    ctx.addPath(plate)
    ctx.setStrokeColor(srgb(0xF4F7FB, 0.16))
    ctx.setLineWidth(hairline(s * 0.018))
    ctx.strokePath()

    ctx.beginPath()
    ctx.addArc(center: center, radius: s * 0.40, startAngle: .pi * 0.20, endAngle: .pi * 0.80, clockwise: false)
    ctx.setStrokeColor(srgb(0xFFFFFF, pixels < 32 ? 0.35 : 0.55))
    ctx.setLineWidth(hairline(s * 0.016))
    ctx.strokePath()

    let arm = s * 0.30
    let gap = s * 0.055
    let tick = hairline(s * 0.010)
    ctx.setStrokeColor(srgb(0xF7FBFF, 0.92))
    ctx.setLineWidth(tick)
    let spokes: [(CGPoint, CGPoint)] = [
        (CGPoint(x: center.x - arm, y: center.y), CGPoint(x: center.x - gap, y: center.y)),
        (CGPoint(x: center.x + gap, y: center.y), CGPoint(x: center.x + arm, y: center.y)),
        (CGPoint(x: center.x, y: center.y - arm), CGPoint(x: center.x, y: center.y - gap)),
        (CGPoint(x: center.x, y: center.y + gap), CGPoint(x: center.x, y: center.y + arm)),
    ]
    for (a, b) in spokes {
        ctx.move(to: a)
        ctx.addLine(to: b)
    }
    ctx.strokePath()

    if pixels >= 128 {
        let mark = s * 0.028
        ctx.setLineWidth(hairline(s * 0.008))
        for end in [CGPoint(x: center.x - arm, y: center.y), CGPoint(x: center.x + arm, y: center.y)] {
            ctx.move(to: CGPoint(x: end.x, y: end.y - mark))
            ctx.addLine(to: CGPoint(x: end.x, y: end.y + mark))
        }
        for end in [CGPoint(x: center.x, y: center.y - arm), CGPoint(x: center.x, y: center.y + arm)] {
            ctx.move(to: CGPoint(x: end.x - mark, y: end.y))
            ctx.addLine(to: CGPoint(x: end.x + mark, y: end.y))
        }
        ctx.strokePath()
    }

    strokeEllipse(ctx, center: center, radius: max(1.5, s * 0.042), width: hairline(s * 0.010), color: srgb(0xF7FBFF, 0.95))
    ctx.setFillColor(srgb(0xF7FBFF))
    let dot = max(0.6, s * 0.012)
    ctx.fillEllipse(in: CGRect(x: center.x - dot, y: center.y - dot, width: dot * 2, height: dot * 2))

    ctx.restoreGState()
    guard let image = ctx.makeImage() else {
        throw NSError(domain: "FieldglassIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not read back icon"])
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "FieldglassIcon", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not create \(url.lastPathComponent)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "FieldglassIcon", code: 5, userInfo: [NSLocalizedDescriptionKey: "Could not write \(url.lastPathComponent)"])
    }
}
