// Renders the 1024×1024 app icon (opaque, full bleed; iOS applies the corner mask).
// Usage: swift Scripts/render_icon.swift <output.png>
import AppKit
import CoreGraphics

let size = 1024
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!

func rgb(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

// Background gradient.
let gradient = CGGradient(colorsSpace: cs, colors: [rgb(0x0E2A3F), rgb(0x2E6B9E)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: size, y: size), options: [])

let c = CGPoint(x: 512, y: 512)
// Reel body with soft shadow.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: CGColor(gray: 0, alpha: 0.35))
ctx.setFillColor(rgb(0xF4F7FA))
ctx.fillEllipse(in: CGRect(x: c.x - 330, y: c.y - 330, width: 660, height: 660))
ctx.restoreGState()

// Six spool holes and the hub, cut in the background's mid tone.
ctx.setFillColor(rgb(0x1D4A6E))
for i in 0..<6 {
    let a = Double(i) * .pi / 3 + .pi / 6
    let p = CGPoint(x: c.x + 185 * cos(a), y: c.y + 185 * sin(a))
    ctx.fillEllipse(in: CGRect(x: p.x - 78, y: p.y - 78, width: 156, height: 156))
}
ctx.fillEllipse(in: CGRect(x: c.x - 46, y: c.y - 46, width: 92, height: 92))
ctx.setFillColor(rgb(0xF4F7FA))
ctx.fillEllipse(in: CGRect(x: c.x - 18, y: c.y - 18, width: 36, height: 36))

// Film strip leaving the reel (tangent at the bottom-right).
ctx.setFillColor(rgb(0xF4F7FA))
ctx.fill(CGRect(x: 512, y: 182, width: 330, height: 54))
ctx.setFillColor(rgb(0x1D4A6E))
for x in stride(from: 600, through: 820, by: 56) {
    ctx.fill(CGRect(x: CGFloat(x), y: 200, width: 28, height: 18))
}

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")
