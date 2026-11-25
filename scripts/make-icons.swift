// Renders the extension's PNG icons from the SF Symbol "cable.connector" into extension/public (flat: Xcode copies the dist folder's files flat into the appex).
// Run from the repo root: swift scripts/make-icons.swift
import AppKit

let out = URL(fileURLWithPath: "extension/public", isDirectory: true)

func png(size: Int, draw: (CGRect) -> Void) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func symbol(_ pointSize: CGFloat, color: NSColor) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    return NSImage(systemSymbolName: "cable.connector", accessibilityDescription: nil)!.withSymbolConfiguration(config)!
}

func drawCentered(_ image: NSImage, in rect: CGRect, fraction: CGFloat) {
    let scale = min(rect.width * fraction / image.size.width, rect.height * fraction / image.size.height)
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
}

// Toolbar: a black glyph on transparent, which Safari tints like its own toolbar buttons.
for size in [16, 32, 48, 64] {
    let data = png(size: size) { rect in drawCentered(symbol(CGFloat(size), color: .black), in: rect, fraction: 0.9) }
    try! data.write(to: out.appending(path: "toolbar-\(size).png"))
}

// Extension list / settings: white glyph on a blue rounded square.
for size in [48, 96, 128, 256, 512] {
    let data = png(size: size) { rect in
        let inset = rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06)
        NSColor(srgbRed: 0.04, green: 0.39, blue: 0.84, alpha: 1).setFill()
        NSBezierPath(roundedRect: inset, xRadius: inset.width * 0.22, yRadius: inset.height * 0.22).fill()
        drawCentered(symbol(CGFloat(size), color: .white), in: inset, fraction: 0.62)
    }
    try! data.write(to: out.appending(path: "icon-\(size).png"))
}
