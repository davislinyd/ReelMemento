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

    /// Reasons derived from the actual file.
    static func unsupportedReason(snapshot: MetadataSnapshot) -> String? {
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
            return String(localized: "Dolby Vision HDR (converting would discard Dolby Vision metadata)")
        }
        if video.isHDR {
            return String(localized: "HDR video (converting to SDR requires your consent and isn't available yet)")
        }
        if !supportedVideoCodecs.contains(video.codec) {
            return String(localized: "Video codec \(video.codec)")
        }
        return nil
    }
}
