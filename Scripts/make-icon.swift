// Renders Assets/AppIcon.svg into Assets/Assets.xcassets/AppIcon.appiconset.
// Usage: swift Scripts/make-icon.swift   (run from the project root)
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let svg = root.appendingPathComponent("Assets/AppIcon.svg")
let out = root.appendingPathComponent("Assets/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
guard let image = NSImage(contentsOf: svg) else { fatalError("Could not read \(svg.path)") }

var entries: [String] = []
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let pixels = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    entries.append("{\"idiom\":\"mac\",\"size\":\"\(points)x\(points)\",\"scale\":\"\(scale)x\",\"filename\":\"\(name)\"}")
}
let contents = "{\"images\":[\(entries.joined(separator: ","))],\"info\":{\"version\":1,\"author\":\"xcode\"}}"
try contents.write(to: out.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
try "{\"info\":{\"version\":1,\"author\":\"xcode\"}}".write(
    to: out.deletingLastPathComponent().appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
print("Wrote \(entries.count) icons to \(out.path)")
