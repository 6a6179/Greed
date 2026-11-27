// Renders the app icons and writes the asset-catalog metadata, plus the copy of the icon the README shows.
// Deterministic: no clocks, no randomness, fixed colour space, so re-running it on the same macOS must leave
// `git status` clean. (Another macOS version may encode the same pixels into different PNG bytes.)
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

func hex(_ value: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    rgb(CGFloat((value >> 16) & 255) / 255, CGFloat((value >> 8) & 255) / 255, CGFloat(value & 255) / 255, alpha)
}

/// A gradient with its colours evenly spaced.
func gradient(_ colors: [CGColor]) -> CGGradient {
    let last = CGFloat(colors.count - 1)
    return CGGradient(colorsSpace: space, colors: colors as CFArray, locations: colors.indices.map { CGFloat($0) / last })!
}

let tileTop = hex(0x1C6B52)
let tileMiddle = hex(0x0E3A2B)
let tileBottom = hex(0x061C14)

/// The eight corners of an emerald-cut outline, clockwise from the top left: a rectangle with its corners cut off.
func octagon(_ cx: CGFloat, _ cy: CGFloat, halfWidth w: CGFloat, halfHeight h: CGFloat, cut c: CGFloat) -> [CGPoint] {
    [CGPoint(x: cx - w + c, y: cy + h), CGPoint(x: cx + w - c, y: cy + h),
     CGPoint(x: cx + w, y: cy + h - c), CGPoint(x: cx + w, y: cy - h + c),
     CGPoint(x: cx + w - c, y: cy - h), CGPoint(x: cx - w + c, y: cy - h),
     CGPoint(x: cx - w, y: cy - h + c), CGPoint(x: cx - w, y: cy + h - c)]
}

func trace(_ ctx: CGContext, _ points: [CGPoint]) {
    ctx.beginPath()
    ctx.addLines(between: points)
    ctx.closePath()
}

/// The whole icon, full bleed, in a square of `side` points with the origin at the bottom left: one emerald-cut stone
/// seen from above and lit from the upper left, on a deep green tile. The tile carries no border of its own, because
/// iOS cuts the icon to its own corner shape and a drawn border would not line up with it.
func drawIcon(_ ctx: CGContext, side s: CGFloat) {
    ctx.drawLinearGradient(gradient([tileTop, tileMiddle, tileBottom]),
                           start: CGPoint(x: s * 0.3, y: s), end: CGPoint(x: s * 0.7, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let middle = CGPoint(x: s * 0.5, y: s * 0.5)
    ctx.drawRadialGradient(gradient([hex(0x34D399, 0.20), hex(0x34D399, 0)]),
                           startCenter: middle, startRadius: 0, endCenter: middle, endRadius: s * 0.5, options: [])

    // A hair below the middle, to balance the pale top facet.
    let cx = s * 0.5, cy = s * 0.494
    let outer = octagon(cx, cy, halfWidth: s * 0.305, halfHeight: s * 0.365, cut: s * 0.112)
    let table = octagon(cx, cy, halfWidth: s * 0.178, halfHeight: s * 0.245, cut: s * 0.06)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.045, color: hex(0x000000, 0.55))
    ctx.setFillColor(hex(0x047857))
    trace(ctx, outer)
    ctx.fillPath()
    ctx.restoreGState()

    // The four bevels between the outline and the table, by corner index: top lightest, bottom darkest.
    func bevel(_ corners: [Int], _ color: UInt32) {
        ctx.setFillColor(hex(color))
        trace(ctx, corners.map { outer[$0] } + corners.reversed().map { table[$0] })
        ctx.fillPath()
    }
    bevel([7, 0, 1, 2], 0xD1FAE5)
    bevel([2, 3], 0x34D399)
    bevel([3, 4, 5, 6], 0x059669)
    bevel([6, 7], 0x6EE7B7)

    // The table is the dark step that makes the bevels read, with one glint across its upper left.
    ctx.saveGState()
    trace(ctx, table)
    ctx.clip()
    ctx.drawLinearGradient(gradient([hex(0x0B9466), hex(0x034C39)]),
                           start: CGPoint(x: cx - s * 0.12, y: cy + s * 0.24), end: CGPoint(x: cx + s * 0.12, y: cy - s * 0.24),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let gx = cx - s * 0.12, gy = cy + s * 0.13, reach = s * 0.6, width = s * 0.06
    ctx.setFillColor(hex(0xFFFFFF, 0.2))
    trace(ctx, [CGPoint(x: gx - reach, y: gy - reach), CGPoint(x: gx - reach + width, y: gy - reach),
                CGPoint(x: gx + reach + width, y: gy + reach), CGPoint(x: gx + reach, y: gy + reach)])
    ctx.fillPath()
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
        // The tile is drawn once, as one layer, and the layer casts the shadow. Filling the shape first to cast it and
        // then drawing the tile over that fill leaves a dark hairline where the two antialiased edges overlap.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -side * 0.01), blur: side * 0.02, color: rgb(0, 0, 0, 0.3))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.addPath(shape)
        ctx.clip()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        drawIcon(ctx, side: art)
        ctx.endTransparencyLayer()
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
