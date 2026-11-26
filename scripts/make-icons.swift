// Renders the app icons and writes the asset-catalog metadata, plus the copy of the icon the README shows.
// Deterministic: no clocks, no randomness, fixed colour space, so re-running it must leave `git status` clean.
// Usage: swift scripts/make-icons.swift   (from anywhere)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

let tileTop = rgb(0.06, 0.23, 0.18)
let tileBottom = rgb(0.02, 0.115, 0.085)
let emerald = rgb(0.063, 0.725, 0.506)  // #10B981, the apps' accent colour

/// The whole icon, full bleed, in a square of `side` points with the origin at the bottom left: a heavy geometric G
/// (an open ring with a flat bar) and a dot at the ring's centre, emerald on a deep green tile.
func drawIcon(_ ctx: CGContext, side s: CGFloat) {
    let tile = CGGradient(colorsSpace: space, colors: [tileTop, tileBottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(tile, start: CGPoint(x: s * 0.5, y: s), end: CGPoint(x: s * 0.5, y: 0),
                           options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0.063, 0.725, 0.506, 0.22), rgb(0.063, 0.725, 0.506, 0)] as CFArray,
                          locations: [0, 1])!
    let middle = CGPoint(x: s * 0.5, y: s * 0.5)
    ctx.drawRadialGradient(glow, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: s * 0.55, options: [])

    // Nudged left and up of the true centre: the bar makes the right side heavier.
    let cx = s * 0.485, cy = s * 0.51
    let weight = s * 0.11
    let radius = s * 0.25
    let outer = radius + weight / 2
    let dotRadius = s * 0.047
    // The ring runs from the upper end of the opening round to where it meets the bar's lower edge.
    let ring = CGMutablePath()
    ring.addArc(center: CGPoint(x: cx, y: cy), radius: radius, startAngle: .pi * 0.24,
                endAngle: 2 * .pi - asin((weight / 2) / outer), clockwise: false)
    let ringShape = ring.copy(strokingWithWidth: weight, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
    let barStart = s * 0.105
    let barEnd = (outer * outer - (weight / 2) * (weight / 2)).squareRoot()
    let bar = CGPath(rect: CGRect(x: cx + barStart, y: cy - weight / 2, width: barEnd - barStart, height: weight), transform: nil)
    let dot = CGPath(ellipseIn: CGRect(x: cx - dotRadius, y: cy - dotRadius, width: dotRadius * 2, height: dotRadius * 2), transform: nil)
    let glyph = ringShape.union(bar, using: .winding).union(dot, using: .winding)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.02, color: rgb(0, 0, 0, 0.25))
    ctx.addPath(glyph)
    ctx.setFillColor(emerald)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(glyph)
    ctx.clip()
    let fill = CGGradient(colorsSpace: space, colors: [rgb(0.431, 0.941, 0.753), rgb(0.204, 0.827, 0.600), emerald] as CFArray,
                          locations: [0, 0.45, 1])!
    ctx.drawLinearGradient(fill, start: CGPoint(x: cx, y: cy + radius + weight), end: CGPoint(x: cx, y: cy - radius - weight), options: [])
    ctx.restoreGState()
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
        let shape = CGPath(roundedRect: rect, cornerWidth: art * 0.2237, cornerHeight: art * 0.2237, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -side * 0.01), blur: side * 0.02, color: rgb(0, 0, 0, 0.3))
        ctx.addPath(shape)
        ctx.setFillColor(tileBottom)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        drawIcon(ctx, side: art)
        ctx.restoreGState()
    } else {
        drawIcon(ctx, side: side)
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

// The README shows the Mac shape, which carries its own rounded corners.
let images = repo.appendingPathComponent("docs/images")
try! FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
writePNG(render(pixels: 512, macStyle: true), to: images.appendingPathComponent("icon.png"))
