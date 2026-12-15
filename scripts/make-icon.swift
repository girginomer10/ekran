#!/usr/bin/env swift
// Renders the Ekran app icon and writes Resources/AppIcon.icns.
//   swift scripts/make-icon.swift [output.icns]
import AppKit
import Foundation

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns"

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let k = s / 1024
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)

    // Body (macOS icon grid: 824 pt squircle centred in a 1024 canvas).
    let body = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 186 * k, cornerHeight: 186 * k, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14 * k), blur: 34 * k, color: color(0x000000, 0.35))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(0x1B2A6B))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let bg = CGGradient(colorsSpace: space,
                        colors: [color(0x5B8CFF), color(0x3A4FD8), color(0x231A6E)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    // Soft glow behind the monitor.
    let glow = CGGradient(colorsSpace: space,
                          colors: [color(0x9FD0FF, 0.55), color(0x9FD0FF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512 * k, y: 560 * k), startRadius: 0,
                           endCenter: CGPoint(x: 512 * k, y: 560 * k), endRadius: 420 * k, options: [])
    // Top sheen.
    let sheen = CGGradient(colorsSpace: space,
                           colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.midY), options: [])
    ctx.restoreGState()

    // Stand.
    let neck = CGMutablePath()
    neck.move(to: CGPoint(x: 462 * k, y: 330 * k))
    neck.addLine(to: CGPoint(x: 562 * k, y: 330 * k))
    neck.addLine(to: CGPoint(x: 580 * k, y: 250 * k))
    neck.addLine(to: CGPoint(x: 444 * k, y: 250 * k))
    neck.closeSubpath()
    ctx.addPath(neck)
    ctx.setFillColor(color(0xDDE6FF, 0.92))
    ctx.fillPath()
    let base = CGPath(roundedRect: CGRect(x: 372 * k, y: 226 * k, width: 280 * k, height: 34 * k),
                      cornerWidth: 17 * k, cornerHeight: 17 * k, transform: nil)
    ctx.addPath(base)
    ctx.setFillColor(color(0xF2F5FF))
    ctx.fillPath()

    // Monitor bezel.
    let bezel = CGRect(x: 214 * k, y: 318 * k, width: 596 * k, height: 400 * k)
    let bezelPath = CGPath(roundedRect: bezel, cornerWidth: 44 * k, cornerHeight: 44 * k, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 26 * k, color: color(0x0A0F33, 0.45))
    ctx.addPath(bezelPath)
    ctx.setFillColor(color(0xF4F7FF))
    ctx.fillPath()
    ctx.restoreGState()

    // Screen.
    let screen = bezel.insetBy(dx: 22 * k, dy: 22 * k)
    let screenPath = CGPath(roundedRect: screen, cornerWidth: 26 * k, cornerHeight: 26 * k, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let screenGradient = CGGradient(colorsSpace: space,
                                    colors: [color(0x2B3F9E), color(0x101A4D)] as CFArray,
                                    locations: [0, 1])!
    ctx.drawLinearGradient(screenGradient, start: CGPoint(x: screen.minX, y: screen.maxY),
                           end: CGPoint(x: screen.maxX, y: screen.minY), options: [])

    // Brightness sun.
    let center = CGPoint(x: screen.midX, y: screen.midY)
    let sunGradient = CGGradient(colorsSpace: space,
                                 colors: [color(0xFFE27A), color(0xFFB13B)] as CFArray,
                                 locations: [0, 1])!
    let sunHalo = CGGradient(colorsSpace: space,
                             colors: [color(0xFFD36B, 0.45), color(0xFFD36B, 0)] as CFArray,
                             locations: [0, 1])!
    ctx.drawRadialGradient(sunHalo, startCenter: center, startRadius: 0, endCenter: center,
                           endRadius: 190 * k, options: [])
    ctx.setStrokeColor(color(0xFFC94D))
    ctx.setLineWidth(22 * k)
    ctx.setLineCap(.round)
    for i in 0..<8 {
        let angle = CGFloat(i) * .pi / 4
        let inner: CGFloat = 104 * k, outer: CGFloat = 142 * k
        ctx.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
        ctx.addLine(to: CGPoint(x: center.x + cos(angle) * outer, y: center.y + sin(angle) * outer))
    }
    ctx.strokePath()
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - 76 * k, y: center.y - 76 * k, width: 152 * k, height: 152 * k))
    ctx.clip()
    ctx.drawLinearGradient(sunGradient, start: CGPoint(x: center.x, y: center.y + 76 * k),
                           end: CGPoint(x: center.x, y: center.y - 76 * k), options: [])
    ctx.restoreGState()

    // Glass reflection.
    let reflection = CGMutablePath()
    reflection.move(to: CGPoint(x: screen.minX, y: screen.maxY))
    reflection.addLine(to: CGPoint(x: screen.minX + screen.width * 0.46, y: screen.maxY))
    reflection.addLine(to: CGPoint(x: screen.minX + screen.width * 0.18, y: screen.minY))
    reflection.addLine(to: CGPoint(x: screen.minX, y: screen.minY))
    reflection.closeSubpath()
    ctx.addPath(reflection)
    ctx.setFillColor(color(0xFFFFFF, 0.07))
    ctx.fillPath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    try data.write(to: url)
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Ekran-\(getpid()).iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

for base in [16, 32, 128, 256, 512] {
    try writePNG(renderIcon(size: base), to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try writePNG(renderIcon(size: base * 2), to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output]
try task.run()
task.waitUntilExit()
try? fm.removeItem(at: iconset)
if task.terminationStatus != 0 {
    FileHandle.standardError.write("iconutil failed (\(task.terminationStatus))\n".data(using: .utf8)!)
    exit(1)
}
print("✓ \(output)")
