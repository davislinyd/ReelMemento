import Foundation
import Photos

/// Classifies sources the MVP can process faithfully. Anything else is rejected with a reason
/// instead of being silently converted (prompt §5.1, §5.6).
enum FormatInspector {

    static let supportedVideoCodecs: Set<String> = ["avc1", "avc3", "hvc1", "hev1"]
    static let proResCodecs: Set<String> = ["apcn", "apch", "apcs", "apco", "ap4h", "ap4x", "aprh", "aprn"]

    /// Reasons derived from Photos media subtypes (available before downloading the file).
    static func unsupportedReason(mediaSubtypes: PHAssetMediaSubtype) -> String? {
        if mediaSubtypes.contains(.videoHighFrameRate) {
            return String(localized: "Slow-motion video (its slow-motion timing is stored separately by Photos)")
        }
        if mediaSubtypes.contains(.videoCinematic) {
            return String(localized: "Cinematic mode video (depth and focus tracks can't be recreated)")
        }
        if mediaSubtypes.contains(.spatialMedia) {
            return String(localized: "Spatial video (stereo layers can't be recreated)")
        }
        if mediaSubtypes.contains(.videoStreamed) {
            return String(localized: "Streamed video")
        }
        return nil
    }

    /// Reasons derived from the actual file. `codec` is the selected output codec, when known.
    static func unsupportedReason(snapshot: MetadataSnapshot, codec: OutputCodec? = nil) -> String? {
        guard let video = snapshot.video else {
            return String(localized: "No video track")
        }
        if snapshot.videoTrackCount > 1 {
            return String(localized: "Multiple video tracks")
        }
        if proResCodecs.contains(video.codec) {
            return String(localized: "ProRes video")
        }
        if video.isDolbyVision {
            // Only profile 8.4 (iPhone) has a plain HLG base layer that can be re-encoded faithfully.
            guard let dv = video.dolbyVision, dv.isHLGCompatible else {
                let name = video.dolbyVision.map { "\($0.profile).\($0.compatibilityID)" } ?? video.codec
                return String(localized: "Dolby Vision profile \(name) isn't supported yet")
            }
        }
        if video.isPQ {
            return String(localized: "HDR10 (PQ) video isn't supported yet")
        }
        if video.isHDR {
            guard video.isHLG else {
                return String(localized: "HDR video (converting to SDR requires your consent and isn't available yet)")
            }
            if codec == .h264 {
                return String(localized: "H.264 can't store HDR. Choose HEVC to keep HDR.")
            }
        }
        if !supportedVideoCodecs.contains(video.codec) && !(video.isDolbyVision && dolbyVisionHEVCCodecs.contains(video.codec)) {
            return String(localized: "Video codec \(video.codec)")
        }
        return nil
    }

    static let dolbyVisionHEVCCodecs: Set<String> = ["dvh1", "dvhe"]
}
