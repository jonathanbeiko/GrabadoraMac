// Genera AppIcon.icns: swift make_icon.swift
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)

    // Fondo: squircle según la plantilla de iconos de macOS (824 pt dentro de 1024)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(path)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [NSColor(calibratedRed: 0.20, green: 0.21, blue: 0.25, alpha: 1).cgColor,
                                 NSColor(calibratedRed: 0.06, green: 0.06, blue: 0.08, alpha: 1).cgColor] as CFArray,
                        locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Onda de audio (barras) detrás del botón
    let heights: [CGFloat] = [70, 130, 210, 150, 260, 190, 110, 0, 0, 0, 0, 0, 110, 190, 260, 150, 210, 130, 70]
    let barW: CGFloat = 26, gap: CGFloat = 14
    let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    var x = 512 - total / 2
    ctx.setFillColor(NSColor(calibratedRed: 0.45, green: 0.85, blue: 0.95, alpha: 0.9).cgColor)
    for h in heights {
        if h > 0 {
            let r = CGRect(x: x, y: 512 - h / 2, width: barW, height: h)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
            ctx.fillPath()
        }
        x += barW + gap
    }

    // Botón REC
    let ringR: CGFloat = 190
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
    ctx.setLineWidth(22)
    ctx.strokeEllipse(in: CGRect(x: 512 - ringR, y: 512 - ringR, width: ringR * 2, height: ringR * 2))
    let dotR: CGFloat = 150
    let dot = CGRect(x: 512 - dotR, y: 512 - dotR, width: dotR * 2, height: dotR * 2)
    ctx.saveGState()
    ctx.addEllipse(in: dot)
    ctx.clip()
    let red = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                         colors: [NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.32, alpha: 1).cgColor,
                                  NSColor(calibratedRed: 0.80, green: 0.06, blue: 0.08, alpha: 1).cgColor] as CFArray,
                         locations: [0, 1])!
    ctx.drawLinearGradient(red, start: CGPoint(x: 512, y: 512 + dotR), end: CGPoint(x: 512, y: 512 - dotR), options: [])
    ctx.restoreGState()
    // Brillo
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.22).cgColor)
    ctx.fillEllipse(in: CGRect(x: 512 - 95, y: 512 + 40, width: 190, height: 90))

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: dir.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: dir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print("iconset → \(dir.path)")
