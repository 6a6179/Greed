// Renders the app icons and writes the asset-catalog metadata. Deterministic: no clocks, no randomness,
// fixed colour space, so re-running it must leave `git status` clean.
// Usage: swift scripts/make-icons.swift   (from anywhere)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let space = CGColorSpace(name: CGColorSpace.sRGB)!

let top = CGColor(colorSpace: space, components: [0.204, 0.827, 0.600, 1])!     // #34D399
let bottom = CGColor(colorSpace: space, components: [0.016, 0.471, 0.341, 1])!  // #047857
let mark = CGColor(colorSpace: space, components: [1, 1, 1, 1])!

/// Outbound-signal mark: a dot with three quarter arcs radiating to the upper right (origin bottom-left).
func drawMark(_ ctx: CGContext, in side: CGFloat) {
    let centre = CGPoint(x: side * 0.27, y: side * 0.27)
    ctx.setStrokeColor(mark)
    ctx.setFillColor(mark)
    ctx.setLineCap(.round)
    ctx.setLineWidth(side * 0.075)
    for radius in [0.22, 0.38, 0.54] as [CGFloat] {
        ctx.beginPath()
        ctx.addArc(center: centre, radius: side * radius,
                   startAngle: 0, endAngle: .pi / 2, clockwise: false)
        ctx.strokePath()
    }
    let dot = side * 0.08
    ctx.fillEllipse(in: CGRect(x: centre.x - dot, y: centre.y - dot, width: dot * 2, height: dot * 2))
}

func drawBackground(_ ctx: CGContext, rect: CGRect) {
    let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: rect.minX, y: rect.maxY),
                           end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
}

/// iOS masks the icon itself, so it is a full-bleed opaque square. macOS does not, so it gets the
/// standard inset rounded shape on a transparent canvas.
func render(pixels: Int, macStyle: Bool) -> CGImage {
    let side = CGFloat(pixels)
    let info = macStyle ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: info.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    if macStyle {
        let art = side * 0.8125
        let rect = CGRect(x: (side - art) / 2, y: (side - art) / 2, width: art, height: art)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -side * 0.01), blur: side * 0.02,
                      color: CGColor(colorSpace: space, components: [0, 0, 0, 0.3])!)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: art * 0.2237, cornerHeight: art * 0.2237, transform: nil))
        ctx.setFillColor(bottom)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: art * 0.2237, cornerHeight: art * 0.2237, transform: nil))
        ctx.clip()
        drawBackground(ctx, rect: rect)
        ctx.restoreGState()
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        drawMark(ctx, in: art)
        ctx.restoreGState()
    } else {
        drawBackground(ctx, rect: CGRect(x: 0, y: 0, width: side, height: side))
        drawMark(ctx, in: side)
    }
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

func writeJSON(_ object: Any, to url: URL) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try! (data + Data("\n".utf8)).write(to: url)
}

let catalogInfo: [String: Any] = ["author": "xcode", "version": 1]

func accentColor(at catalog: URL) {
    let dir = catalog.appendingPathComponent("AccentColor.colorset")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let color: [String: Any] = [
        "color-space": "srgb",
        "components": ["alpha": "1.000", "red": "0.063", "green": "0.725", "blue": "0.506"],
    ]
    writeJSON(["colors": [["color": color, "idiom": "universal"]], "info": catalogInfo], to: dir.appendingPathComponent("Contents.json"))
}

// iOS: one 1024 universal icon; Xcode derives every other size.
let iosCatalog = repo.appendingPathComponent("App/iOS/Assets.xcassets")
let iosSet = iosCatalog.appendingPathComponent("AppIcon.appiconset")
try! FileManager.default.createDirectory(at: iosSet, withIntermediateDirectories: true)
writePNG(render(pixels: 1024, macStyle: false), to: iosSet.appendingPathComponent("AppIcon-1024.png"))
writeJSON(["images": [["filename": "AppIcon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"]],
           "info": catalogInfo], to: iosSet.appendingPathComponent("Contents.json"))
writeJSON(["info": catalogInfo], to: iosCatalog.appendingPathComponent("Contents.json"))
accentColor(at: iosCatalog)

// macOS: the ten classic slots.
let macCatalog = repo.appendingPathComponent("App/macOS/Assets.xcassets")
let macSet = macCatalog.appendingPathComponent("AppIcon.appiconset")
try! FileManager.default.createDirectory(at: macSet, withIntermediateDirectories: true)
var macImages: [[String: Any]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        writePNG(render(pixels: points * scale, macStyle: true), to: macSet.appendingPathComponent(name))
        macImages.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
    }
}
writeJSON(["images": macImages, "info": catalogInfo], to: macSet.appendingPathComponent("Contents.json"))
writeJSON(["info": catalogInfo], to: macCatalog.appendingPathComponent("Contents.json"))
accentColor(at: macCatalog)
