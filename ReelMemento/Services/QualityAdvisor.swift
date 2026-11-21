import CoreGraphics
import Foundation

/// Situations where a conversion is likely to lose noticeably more picture quality than usual.
/// Shown before compression starts so the user can decide; never blocks on its own.
enum QualityWarning: Hashable, Sendable {
    /// The source bitrate is already at or below what the encoder would aim for at the selected
    /// quality level, so the new file is squeezed further than that target: little space saved,
    /// visible generation loss.
    case alreadyCompressed(sourceMbps: Double, targetMbps: Double)
    /// The long edge shrinks to a third or less (e.g. 4K → 720p): fine detail and small text blur.
    case largeDownscale(from: String, to: String)
    /// Dolby Vision per-frame metadata will be recreated by the encoder, not copied.
    case dolbyVisionRegenerated

    var message: String {
        switch self {
        case .alreadyCompressed(let s, let t):
            String(localized: "Already highly compressed (\(String(format: "%.1f", s)) Mb/s; target \(String(format: "%.1f", t)) Mb/s). Compressing again saves little space and can visibly reduce quality.")
        case .largeDownscale(let from, let to):
            String(localized: "Large size reduction (\(from) → \(to)). Fine detail and small text will look softer.")
        case .dolbyVisionRegenerated:
            String(localized: "Dolby Vision metadata will be recreated by the encoder, so bright highlights may look slightly different on Dolby Vision screens.")
        }
    }
}

enum QualityAdvisor {
    /// Long-edge ratio at or above which a downscale counts as large.
    static let largeDownscaleRatio = 3.0

    static func assess(video v: VideoTrackInfo, profile: CompressionProfile,
                       hdrMetadataMode: HDRMetadataMode = VideoTranscoder().hdrMetadataMode) -> [QualityWarning] {
        var warnings: [QualityWarning] = []
        let natural = CGSize(width: v.naturalWidth, height: v.naturalHeight)
        let target = VideoGeometry.targetNaturalSize(natural: natural, transform: v.transform.cgAffineTransform,
                                                     preset: profile.resolution)
        let normal = VideoTranscoder.targetBitrate(width: Int(target.width), height: Int(target.height),
                                                   fps: v.nominalFrameRate, codec: profile.codec,
                                                   quality: profile.quality, sourceBitrate: 0, hdr: v.isHLG)
        // The transcoder caps the target at 90 % of the source; a cap below the normal target means
        // the encoder must squeeze harder than usual.
        if v.estimatedDataRate > 0, v.estimatedDataRate * 0.9 < Double(normal) {
            warnings.append(.alreadyCompressed(sourceMbps: v.estimatedDataRate / 1_000_000, targetMbps: Double(normal) / 1_000_000))
        }
        let srcLong = Double(max(v.naturalWidth, v.naturalHeight))
        let outLong = Double(max(target.width, target.height))
        if outLong > 0, srcLong / outLong >= largeDownscaleRatio {
            let out = VideoGeometry.displaySize(natural: target,
                                                transform: VideoGeometry.scaledTransform(v.transform.cgAffineTransform, from: natural, to: target))
            warnings.append(.largeDownscale(from: "\(v.displayWidth)×\(v.displayHeight)", to: "\(Int(out.width))×\(Int(out.height))"))
        }
        if v.dolbyVision != nil, hdrMetadataMode == .regenerate {
            warnings.append(.dolbyVisionRegenerated)
        }
        return warnings
    }
}
