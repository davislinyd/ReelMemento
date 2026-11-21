import CoreGraphics
import Foundation

/// Pure geometry helpers. The pipeline never rotates pixels: it scales the *encoded* (natural)
/// frame and keeps the source `preferredTransform`, so orientation survives unchanged.
enum VideoGeometry {

    /// Display size = natural size after applying the track transform (`naturalSize` alone is wrong
    /// for portrait iPhone clips, which are stored landscape with a 90° transform).
    static func displaySize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(r.width).rounded(), height: abs(r.height).rounded())
    }

    /// Scale factor that fits the display size inside the preset without upscaling.
    static func scaleFactor(display: CGSize, preset: ResolutionPreset) -> CGFloat {
        guard let edges = preset.maxEdges, display.width > 0, display.height > 0 else { return 1 }
        let long = max(display.width, display.height)
        let short = min(display.width, display.height)
        return min(1, CGFloat(edges.long) / long, CGFloat(edges.short) / short)
    }

    /// Encoded (natural) output size. Even dimensions are required by the 4:2:0 encoders.
    static func targetNaturalSize(natural: CGSize, transform: CGAffineTransform, preset: ResolutionPreset) -> CGSize {
        let scale = scaleFactor(display: displaySize(natural: natural, transform: transform), preset: preset)
        if scale >= 1 { return CGSize(width: evenFloor(natural.width), height: evenFloor(natural.height)) }
        return CGSize(width: evenRound(natural.width * scale), height: evenRound(natural.height * scale))
    }

    /// The source transform with its translation re-expressed for the scaled natural size.
    /// Rotation transforms translate by the natural width/height, so the translation must follow
    /// the new size or the frame would be displaced off-screen.
    static func scaledTransform(_ t: CGAffineTransform, from natural: CGSize, to target: CGSize) -> CGAffineTransform {
        guard natural.width > 0, natural.height > 0 else { return t }
        let sx = target.width / natural.width
        let sy = target.height / natural.height
        // Translation components map from natural-space axes; scale tx/ty by the axis they came from.
        let tx = abs(t.c) > abs(t.a) ? t.tx * sy : t.tx * sx
        let ty = abs(t.b) > abs(t.d) ? t.ty * sx : t.ty * sy
        return CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: tx, ty: ty)
    }

    private static func evenRound(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded() * 2) }
    private static func evenFloor(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded(.down) * 2) }
}

extension AffineTransformValue {
    init(_ t: CGAffineTransform) {
        self.init(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty)
    }
    var cgAffineTransform: CGAffineTransform {
        CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
    }
}
