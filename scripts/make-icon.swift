// Renders Packaging/AppIcon.svg into Packaging/AppIcon.icns, and .github/assets/icon.png for the READMEs.
// Run: xcrun swift scripts/make-icon.swift (Xcode's Swift: run as a script, the one mise.toml pins doesn't find AppKit)
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("Packaging/AppIcon.svg")
let output = root.appendingPathComponent("Packaging/AppIcon.icns")
guard let icon = NSImage(contentsOf: source) else { fatalError("can't read \(source.path)") }

/// The drawing, which is an 824 pt shape on macOS's 1024 pt grid, with the shadow macOS icons have.
func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    let scale = CGFloat(pixels) / 1024
    context.cgContext.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale,
                                color: NSColor.black.withAlphaComponent(0.35).cgColor)
    // One shadow for the whole drawing, not one for each shape in it.
    context.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
    icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    context.cgContext.endTransparencyLayer()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
try render(256).write(to: root.appendingPathComponent(".github/assets/icon.png"))

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
print(iconutil.terminationStatus == 0 ? "wrote \(output.path)" : "iconutil failed")
