// Draws the app icon: swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

let output = CommandLine.arguments[1]
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiskClean-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
}

/// The tiles of a small map, in a 100 × 100 square with the origin at the top left
let tiles: [(CGRect, UInt32)] = [
    (CGRect(x: 0, y: 0, width: 58, height: 62), 0xc9ccd1), (CGRect(x: 0, y: 62, width: 34, height: 38), 0x257de0),
    (CGRect(x: 34, y: 62, width: 24, height: 38), 0xc9ccd1), (CGRect(x: 58, y: 0, width: 42, height: 40), 0x00b894),
    (CGRect(x: 58, y: 40, width: 24, height: 32), 0xf47230), (CGRect(x: 82, y: 40, width: 18, height: 32), 0xc9ccd1),
    (CGRect(x: 58, y: 72, width: 42, height: 28), 0xe3e5e8),
]

func draw(_ pixels: Int, _ name: String) throws {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let unit = CGFloat(pixels) / 1024
    let plate = CGRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    let shape = NSBezierPath(roundedRect: plate, xRadius: 185 * unit, yRadius: 185 * unit)
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 22 * unit
    shadow.shadowOffset = NSSize(width: 0, height: -10 * unit)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor.white.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    shape.addClip()
    let inner = plate.insetBy(dx: 78 * unit, dy: 78 * unit), gap = max(1, 13 * unit)
    for (tile, hex) in tiles {
        let rect = CGRect(x: inner.minX + tile.minX / 100 * inner.width, y: inner.maxY - tile.maxY / 100 * inner.height,
                          width: tile.width / 100 * inner.width, height: tile.height / 100 * inner.height).insetBy(dx: gap / 2, dy: gap / 2)
        color(hex).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 26 * unit, yRadius: 26 * unit).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
}

for size in [16, 32, 128, 256, 512] {
    try draw(size, "icon_\(size)x\(size).png")
    try draw(size * 2, "icon_\(size)x\(size)@2x.png")
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", folder.path, "-o", output]
try tool.run()
tool.waitUntilExit()
if CommandLine.arguments.count > 2 { try FileManager.default.copyItem(atPath: folder.path + "/icon_128x128@2x.png", toPath: CommandLine.arguments[2]) }
exit(tool.terminationStatus)
