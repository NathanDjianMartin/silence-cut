import AppKit

// Renders AppIcon.icns (app, gold on a dark tile) and ExtensionIcon.icns (Final Cut's extension menu, white glyph)
// from Sources/Logo.swift.
// swiftc -o /tmp/make_icon Sources/Logo.swift Assets/IconMaker/main.swift && /tmp/make_icon Assets
let out = URL(fileURLWithPath: CommandLine.arguments[1])
for (name, draw) in [("AppIcon", { (r: CGRect) in Logo.draw(in: r, tile: true) }), ("ExtensionIcon", { Logo.drawGlyph(in: $0) })] {
let set = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(CGRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("\(name).icns").path]
try p.run(); p.waitUntilExit()
let preview = out.appendingPathComponent("\(name)-preview.png")
try? FileManager.default.removeItem(at: preview)
try FileManager.default.copyItem(at: set.appendingPathComponent("icon_512x512@2x.png"), to: preview)
}
