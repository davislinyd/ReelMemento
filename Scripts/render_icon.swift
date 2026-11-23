// Renders the 1024×1024 app icons (opaque, full bleed; iOS applies the corner mask):
// AppIcon-1024.png (default), AppIcon-1024-dark.png and AppIcon-1024-tinted.png (iOS 18+).
// A large film frame shrinks, through two translucent ghosts, into a smaller one: a smaller copy of the same video.
// Usage: swift Scripts/render_icon.swift <AppIcon.appiconset directory>
import AppKit
import CoreGraphics

let size = 1024
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let cs = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// Colors listed bottom to top, evenly spaced unless `locations` is given.
func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// Polygon in unit coordinates of `r`, corners rounded with `radius`.
func polygon(_ r: CGRect, _ pts: [(CGFloat, CGFloat)], _ radius: CGFloat) -> CGPath {
    let v = pts.map { CGPoint(x: r.minX + $0.0 * r.width, y: r.minY + $0.1 * r.height) }
    let p = CGMutablePath()
    p.move(to: CGPoint(x: (v[0].x + v[1].x) / 2, y: (v[0].y + v[1].y) / 2))
    for i in 1...v.count { p.addArc(tangent1End: v[i % v.count], tangent2End: v[(i + 1) % v.count], radius: radius) }
    p.closeSubpath()
    return p
}

// Rounded play triangle of height `h`, shifted right for optical centering.
func playTriangle(_ c: CGPoint, _ h: CGFloat) -> CGPath {
    let w = h * 0.88, left = c.x - w * 0.42
    let v = [CGPoint(x: left, y: c.y + h / 2), CGPoint(x: left + w, y: c.y), CGPoint(x: left, y: c.y - h / 2)]
    let p = CGMutablePath()
    p.move(to: CGPoint(x: left, y: c.y))
    for i in 0..<3 { p.addArc(tangent1End: v[i], tangent2End: v[(i + 1) % 3], radius: h * 0.16) }
    p.closeSubpath()
    return p
}

struct Palette {
    var background: CGGradient
    var frame: CGColor, holes: CGColor, ghost: CGColor, shadow: CGColor
    var sky: CGGradient, farHills: CGColor, nearHills: CGColor
    var badge: CGColor, badgeTriangle: CGColor
}

let duskSky = gradient([rgb(0xFF9A7A), rgb(0xC0509E), rgb(0x4A2C9E), rgb(0x161A4A)], [0, 0.28, 0.62, 1])

let light = Palette(background: gradient([rgb(0xEEEEF4), rgb(0xFFFFFF)]),
                    frame: rgb(0x17142E), holes: rgb(0xFFFFFF, 0.92), ghost: rgb(0x17142E, 0.22),
                    shadow: rgb(0x1E1060, 0.35), sky: duskSky, farHills: rgb(0x6B48C8), nearHills: rgb(0x2E2178),
                    badge: rgb(0xFFFFFF, 0.94), badgeTriangle: rgb(0x4A2C9E))
var dark = light
dark.background = gradient([rgb(0x17142A), rgb(0x34305A)])
dark.frame = rgb(0xD9D3F7)
dark.holes = rgb(0x1E1A3A)
dark.ghost = rgb(0xFFFFFF, 0.18)
dark.shadow = rgb(0x000000, 0.5)
let tinted = Palette(background: gradient([rgb(0x000000), rgb(0x000000)]),
                     frame: rgb(0xD8D8D8), holes: rgb(0x000000), ghost: rgb(0xFFFFFF, 0.22),
                     shadow: rgb(0x000000, 0), sky: gradient([rgb(0x8A8A8A), rgb(0x3A3A3A)]),
                     farHills: rgb(0x9A9A9A), nearHills: rgb(0x6A6A6A),
                     badge: rgb(0xFFFFFF), badgeTriangle: rgb(0x3A3A3A))

// Starry dusk over hills inside `r`, optionally with a play badge.
func scene(_ ctx: CGContext, _ r: CGRect, _ clip: CGPath, _ pal: Palette, badge: Bool) {
    ctx.saveGState()
    ctx.addPath(clip)
    ctx.clip()
    ctx.drawLinearGradient(pal.sky, start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [])
    let stars: [(CGFloat, CGFloat, CGFloat)] = [(0.1, 0.88, 1), (0.3, 0.94, 0.7), (0.52, 0.86, 1.1), (0.74, 0.93, 0.7),
                                                (0.9, 0.8, 1), (0.86, 0.64, 0.6), (0.08, 0.66, 0.7), (0.62, 0.74, 0.6)]
    for (x, y, s) in stars {
        let c = CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height), d = r.height * 0.016 * s
        let glow = gradient([rgb(0xFFFFFF, 0.35), rgb(0xFFFFFF, 0)])
        ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: d * 3, options: [])
        ctx.setFillColor(rgb(0xFFFFFF, 0.92))
        ctx.fillEllipse(in: CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
    }
    ctx.addPath(polygon(r, [(-0.1, -0.1), (-0.1, 0.3), (0.32, 0.6), (0.6, 0.34), (0.8, 0.48), (1.1, 0.28), (1.1, -0.1)],
                        r.height * 0.08))
    ctx.setFillColor(pal.farHills)
    ctx.fillPath()
    ctx.addPath(polygon(r, [(-0.1, -0.1), (-0.1, 0.18), (0.2, 0.36), (0.52, 0.12), (0.8, 0.34), (1.1, 0.16), (1.1, -0.1)],
                        r.height * 0.1))
    ctx.setFillColor(pal.nearHills)
    ctx.fillPath()
    if badge {
        let c = CGPoint(x: r.midX, y: r.midY), br = r.height * 0.19
        ctx.setFillColor(pal.badge)
        ctx.fillEllipse(in: CGRect(x: c.x - br, y: c.y - br, width: 2 * br, height: 2 * br))
        ctx.addPath(playTriangle(CGPoint(x: c.x + br * 0.04, y: c.y), br * 0.95))
        ctx.setFillColor(pal.badgeTriangle)
        ctx.fillPath()
    }
    ctx.restoreGState()
}

// Film frame with six sprocket holes along the top and bottom; proportions scale with its width.
func filmFrame(_ ctx: CGContext, _ f: CGRect, _ pal: Palette, badge: Bool) {
    let k = f.width / 526
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18 * k), blur: 40 * k, color: pal.shadow)
    ctx.addPath(roundedRect(f, 66 * k))
    ctx.setFillColor(pal.frame)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.setFillColor(pal.holes)
    let holeWidth = 38 * k, margin = 62 * k, pitch = (f.width - 2 * margin - holeWidth) / 5
    for i in 0..<6 {
        let x = f.minX + margin + CGFloat(i) * pitch
        for y in [f.minY + 20 * k, f.maxY - 48 * k] {
            ctx.addPath(roundedRect(CGRect(x: x, y: y, width: holeWidth, height: 28 * k), 8 * k))
            ctx.fillPath()
        }
    }
    let inner = CGRect(x: f.minX + 24 * k, y: f.minY + 66 * k, width: f.width - 48 * k, height: f.height - 132 * k)
    scene(ctx, inner, roundedRect(inner, 20 * k), pal, badge: badge)
}

let big = CGRect(x: 104, y: 404, width: 620, height: 468)
let small = CGRect(x: 446, y: 140, width: 474, height: 358)

func render(_ name: String, _ pal: Palette) {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.drawLinearGradient(pal.background, start: .zero, end: CGPoint(x: 0, y: size), options: [])
    filmFrame(ctx, big, pal, badge: false)
    for t: CGFloat in [0.36, 0.68] {
        let r = CGRect(x: big.minX + (small.minX - big.minX) * t, y: big.minY + (small.minY - big.minY) * t,
                       width: big.width + (small.width - big.width) * t,
                       height: big.height + (small.height - big.height) * t)
        ctx.addPath(roundedRect(r, 66 * r.width / 526))
        ctx.setFillColor(pal.ghost)
        ctx.fillPath()
    }
    filmFrame(ctx, small, pal, badge: true)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    let url = outDir.appendingPathComponent(name)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    print("wrote \(url.path)")
}

render("AppIcon-1024.png", light)
render("AppIcon-1024-dark.png", dark)
render("AppIcon-1024-tinted.png", tinted)
