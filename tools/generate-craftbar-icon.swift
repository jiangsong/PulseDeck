#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

func drawIcon(size: CGFloat) -> CGImage {
    let px = Int(size)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    let s = size / 1024.0
    ctx.scaleBy(x: s, y: s)

    // macOS HIG icon grid: 824x824 squircle centered in 1024x1024 canvas
    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 185
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Outer ambient shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -22), blur: 42, color: CGColor(gray: 0, alpha: 0.42))
    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.10, blue: 0.16, alpha: 1))
    ctx.addPath(cardPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle card
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // Deep slate-indigo gradient backdrop
    let bgColors = [
        CGColor(srgbRed: 0.14, green: 0.18, blue: 0.29, alpha: 1),
        CGColor(srgbRed: 0.08, green: 0.10, blue: 0.17, alpha: 1),
        CGColor(srgbRed: 0.05, green: 0.06, blue: 0.11, alpha: 1)
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(bgGradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Subtle radial top-left ambient glow
    let glowColors = [
        CGColor(srgbRed: 0.30, green: 0.62, blue: 0.98, alpha: 0.24),
        CGColor(srgbRed: 0.30, green: 0.62, blue: 0.98, alpha: 0.0)
    ] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 260, y: 820), startRadius: 0,
                           endCenter: CGPoint(x: 260, y: 820), endRadius: 520, options: [])

    // Top Menu Bar Strip (CraftBar signature)
    let barRect = CGRect(x: 164, y: 744, width: 696, height: 92)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 34, cornerHeight: 34, transform: nil)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11))
    ctx.addPath(barPath)
    ctx.fillPath()
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(3)
    ctx.addPath(barPath)
    ctx.strokePath()

    // Menu bar left pill & right status indicators
    let leftPill = CGPath(roundedRect: CGRect(x: 198, y: 777, width: 118, height: 26), cornerWidth: 13, cornerHeight: 13, transform: nil)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78))
    ctx.addPath(leftPill)
    ctx.fillPath()

    let dotColors: [CGColor] = [
        CGColor(srgbRed: 0.24, green: 0.89, blue: 0.72, alpha: 0.95),
        CGColor(srgbRed: 0.32, green: 0.72, blue: 1.00, alpha: 0.95),
        CGColor(srgbRed: 1.00, green: 0.68, blue: 0.26, alpha: 0.95)
    ]
    for (idx, col) in dotColors.enumerated() {
        let dx = 682 + CGFloat(idx) * 52
        ctx.setFillColor(col)
        ctx.fillEllipse(in: CGRect(x: dx, y: 774, width: 32, height: 32))
    }

    // 2x2 Bento Workbench Tiles
    let leftX: CGFloat = 164
    let tileW: CGFloat = 328
    let tileH: CGFloat = 250
    let rowGap: CGFloat = 36
    let row2Y: CGFloat = 172
    let row1Y: CGFloat = row2Y + tileH + rowGap
    let col2X: CGFloat = leftX + tileW + 40

    func drawTile(_ rect: CGRect, tint: CGColor) {
        let path = CGPath(roundedRect: rect, cornerWidth: 54, cornerHeight: 54, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(tint)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16))
        ctx.setLineWidth(3)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    let tl = CGRect(x: leftX, y: row1Y, width: tileW, height: tileH)
    let tr = CGRect(x: col2X, y: row1Y, width: tileW, height: tileH)
    let bl = CGRect(x: leftX, y: row2Y, width: tileW, height: tileH)
    let br = CGRect(x: col2X, y: row2Y, width: tileW, height: tileH)

    drawTile(tl, tint: CGColor(srgbRed: 0.10, green: 0.25, blue: 0.26, alpha: 0.72))
    drawTile(tr, tint: CGColor(srgbRed: 0.10, green: 0.21, blue: 0.36, alpha: 0.72))
    drawTile(bl, tint: CGColor(srgbRed: 0.29, green: 0.19, blue: 0.14, alpha: 0.72))
    drawTile(br, tint: CGColor(srgbRed: 0.22, green: 0.18, blue: 0.34, alpha: 0.72))

    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // 1. Top-Left Tile: Telemetry Pulse Waveform (Mint)
    let mint = CGColor(srgbRed: 0.25, green: 0.92, blue: 0.74, alpha: 1)
    ctx.setStrokeColor(mint)
    ctx.setLineWidth(20)
    ctx.beginPath()
    let wy = tl.midY
    ctx.move(to: CGPoint(x: tl.minX + 46, y: wy))
    ctx.addLine(to: CGPoint(x: tl.minX + 104, y: wy))
    ctx.addLine(to: CGPoint(x: tl.minX + 138, y: wy + 66))
    ctx.addLine(to: CGPoint(x: tl.minX + 184, y: wy - 64))
    ctx.addLine(to: CGPoint(x: tl.minX + 220, y: wy + 24))
    ctx.addLine(to: CGPoint(x: tl.minX + 246, y: wy))
    ctx.addLine(to: CGPoint(x: tl.maxX - 46, y: wy))
    ctx.strokePath()

    // 2. Top-Right Tile: Screenshot Viewfinder + Pin Dot (Sky Blue)
    let sky = CGColor(srgbRed: 0.36, green: 0.78, blue: 1.00, alpha: 1)
    ctx.setStrokeColor(sky)
    ctx.setLineWidth(18)
    let vf = CGRect(x: tr.midX - 78, y: tr.midY - 62, width: 156, height: 124)
    let arm: CGFloat = 38
    func bracket(_ p1: CGPoint, _ corner: CGPoint, _ p2: CGPoint) {
        ctx.beginPath()
        ctx.move(to: p1); ctx.addLine(to: corner); ctx.addLine(to: p2)
        ctx.strokePath()
    }
    bracket(CGPoint(x: vf.minX, y: vf.maxY - arm), CGPoint(x: vf.minX, y: vf.maxY), CGPoint(x: vf.minX + arm, y: vf.maxY))
    bracket(CGPoint(x: vf.maxX - arm, y: vf.maxY), CGPoint(x: vf.maxX, y: vf.maxY), CGPoint(x: vf.maxX, y: vf.maxY - arm))
    bracket(CGPoint(x: vf.minX, y: vf.minY + arm), CGPoint(x: vf.minX, y: vf.minY), CGPoint(x: vf.minX + arm, y: vf.minY))
    bracket(CGPoint(x: vf.maxX - arm, y: vf.minY), CGPoint(x: vf.maxX, y: vf.minY), CGPoint(x: vf.maxX, y: vf.minY + arm))
    ctx.setFillColor(CGColor(srgbRed: 0.75, green: 0.93, blue: 1.0, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: tr.midX - 20, y: tr.midY - 20, width: 40, height: 40))

    // 3. Bottom-Left Tile: Disk / Space Gauge Arc (Amber)
    let amberTrack = CGColor(srgbRed: 1, green: 0.70, blue: 0.30, alpha: 0.25)
    let amber = CGColor(srgbRed: 1, green: 0.68, blue: 0.26, alpha: 1)
    let gaugeCenter = CGPoint(x: bl.midX, y: bl.midY - 8)
    let gaugeRadius: CGFloat = 66
    ctx.setStrokeColor(amberTrack)
    ctx.setLineWidth(20)
    ctx.beginPath()
    ctx.addArc(center: gaugeCenter, radius: gaugeRadius, startAngle: .pi * 1.15, endAngle: -.pi * 0.15, clockwise: true)
    ctx.strokePath()

    ctx.setStrokeColor(amber)
    ctx.beginPath()
    ctx.addArc(center: gaugeCenter, radius: gaugeRadius, startAngle: .pi * 1.15, endAngle: .pi * 0.22, clockwise: true)
    ctx.strokePath()
    ctx.setFillColor(amber)
    ctx.fillEllipse(in: CGRect(x: gaugeCenter.x - 16, y: gaugeCenter.y - 16, width: 32, height: 32))

    // 4. Bottom-Right Tile: Clock & Sky Dial (Lavender / Gold)
    let lavender = CGColor(srgbRed: 0.74, green: 0.64, blue: 1.0, alpha: 1)
    let dialCenter = CGPoint(x: br.midX, y: br.midY)
    let dialRadius: CGFloat = 66
    ctx.setStrokeColor(lavender)
    ctx.setLineWidth(16)
    ctx.strokeEllipse(in: CGRect(x: dialCenter.x - dialRadius, y: dialCenter.y - dialRadius,
                                 width: dialRadius * 2, height: dialRadius * 2))
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.86, blue: 0.42, alpha: 1))
    ctx.setLineWidth(16)
    ctx.beginPath()
    ctx.move(to: dialCenter)
    ctx.addLine(to: CGPoint(x: dialCenter.x, y: dialCenter.y + 38))
    ctx.move(to: dialCenter)
    ctx.addLine(to: CGPoint(x: dialCenter.x + 28, y: dialCenter.y - 12))
    ctx.strokePath()

    // Crisp inner glass rim highlight on squircle
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(4)
    ctx.addPath(cardPath)
    ctx.strokePath()

    ctx.restoreGState()
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "CraftBarIcon", code: 1)
    }
    try data.write(to: url, options: .atomic)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate-craftbar-icon.swift <output.icns> [preview.png]\n", stderr)
    exit(1)
}
let outICNS = URL(fileURLWithPath: args[1])
let previewURL = args.count >= 3 ? URL(fileURLWithPath: args[2]) : nil

let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CraftBar-\(UUID().uuidString).iconset", isDirectory: true)
try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

let specs: [(String, CGFloat)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

var hiRes: CGImage?
for (name, px) in specs {
    let img = drawIcon(size: px)
    if px == 1024 { hiRes = img }
    try writePNG(img, to: tempDir.appendingPathComponent(name))
}
if let previewURL, let hiRes {
    try writePNG(hiRes, to: previewURL)
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", tempDir.path, "-o", outICNS.path]
try process.run()
process.waitUntilExit()
if process.terminationStatus != 0 {
    exit(process.terminationStatus)
}
print("Generated \(outICNS.path)")
