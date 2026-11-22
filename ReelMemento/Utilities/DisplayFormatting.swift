import SwiftUI

extension ConversionState {
    var label: LocalizedStringKey {
        switch self {
        case .queued: "Queued"
        case .fetchingOriginal: "Fetching original"
        case .readingMetadata: "Reading metadata"
        case .transcoding: "Compressing"
        case .writingMetadata: "Writing metadata"
        case .verifyingFile: "Verifying file"
        case .savingToPhotos: "Saving to Photos"
        case .verifyingPhotosAsset: "Verifying in Photos"
        case .completedVerified: "Verified"
        case .completedWithWarnings: "Completed with warnings"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .unsupported: "Unsupported"
        }
    }

    var symbol: String {
        switch self {
        case .queued: "clock"
        case .completedVerified: "checkmark.seal.fill"
        case .completedWithWarnings: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        case .cancelled: "stop.circle"
        case .unsupported: "nosign"
        default: "gearshape.2"
        }
    }

    var tint: Color {
        switch self {
        case .completedVerified: .green
        case .completedWithWarnings: .orange
        case .failed: .red
        case .unsupported, .cancelled, .queued: .secondary
        default: .accentColor
        }
    }
}

extension ComparisonStatus {
    var label: LocalizedStringKey {
        switch self {
        case .preserved: "Preserved"
        case .changedAsExpected: "Expected change"
        case .missing: "Missing"
        case .mismatched: "Mismatched"
        case .unsupported: "Unsupported"
        case .unverifiable: "Unverifiable"
        case .notPresentInSource: "Not in original"
        }
    }

    var symbol: String {
        switch self {
        case .preserved: "checkmark.circle.fill"
        case .changedAsExpected: "arrow.triangle.2.circlepath.circle.fill"
        case .notPresentInSource: "minus.circle"
        case .missing: "xmark.circle.fill"
        case .mismatched: "exclamationmark.circle.fill"
        case .unsupported: "nosign"
        case .unverifiable: "questionmark.circle"
        }
    }

    /// Green only for values that were independently checked and found equal.
    var tint: Color {
        switch self {
        case .preserved: .green
        case .changedAsExpected: .blue
        case .notPresentInSource: .secondary
        case .missing, .mismatched: .red
        case .unsupported, .unverifiable: .orange
        }
    }
}

extension MetadataField {
    var label: LocalizedStringKey {
        switch self {
        case .captureDate: "Capture date"
        case .captureUTCOffset: "Time zone offset"
        case .location: "GPS location"
        case .altitude: "GPS altitude"
        case .make: "Camera make"
        case .model: "Camera model"
        case .software: "Software"
        case .orientation: "Orientation"
        case .duration: "Duration"
        case .resolution: "Resolution"
        case .videoCodec: "Video codec"
        case .frameRate: "Frame rate"
        case .audioTracks: "Audio"
        case .hdr: "Dynamic range"
        case .dolbyVision: "Dolby Vision"
        case .luminance: "Brightness (sampled frames)"
        case .timedMetadataTracks: "Timed metadata tracks"
        case .playback: "Playback"
        case .additionalMetadata: "Other metadata"
        case .photosCreationDate: "Creation date (Photos)"
        case .photosLocation: "Location (Photos)"
        case .photosFavorite: "Favorite"
        case .photosAlbums: "Albums"
        case .photosMediaType: "Video asset (Photos)"
        }
    }
}

extension VerificationLevel {
    var label: LocalizedStringKey {
        switch self {
        case .file: "Original file → compressed file"
        case .photosAsset: "Original Photos item → new Photos item"
        case .importedFile: "Original file → file stored in Photos"
        }
    }
}

extension ResolutionPreset {
    var label: LocalizedStringKey {
        switch self {
        case .original: "Original resolution"
        case .p2160: "2160p (4K)"
        case .p1440: "1440p (QHD)"
        case .p1080: "1080p (Full HD)"
        case .p720: "720p (HD)"
        case .p540: "540p"
        }
    }
}

extension QualityLevel {
    var label: LocalizedStringKey {
        switch self {
        case .high: "High quality"
        case .standard: "Standard"
        case .compact: "Smaller file"
        }
    }

    /// How the level differs from the others (percentages follow `bitrateMultiplier`).
    var summary: LocalizedStringKey {
        switch self {
        case .high: "Larger file, closest to the original (about 40% more data than Standard)."
        case .standard: "Balanced size and quality, suits most videos."
        case .compact: "Saves the most space; fine detail and fast motion may look softer (about 30% less data than Standard)."
        }
    }
}

extension Appearance {
    var label: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum Formatters {
    static func bytes(_ value: Int64?) -> String {
        guard let value else { return String(localized: "Unknown") }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// Estimated sizes are always marked with "≈".
    static func size(_ info: VideoSizeInfo?) -> String? {
        guard let info else { return nil }
        let text = ByteCountFormatter.string(fromByteCount: info.bytes, countStyle: .file)
        return info.isEstimate ? "≈" + text : text
    }

    static func codecName(_ fourCC: String) -> String {
        switch fourCC {
        case "hvc1", "hev1": "HEVC"
        case "avc1", "avc3": "H.264"
        case "dvh1", "dvhe": "Dolby Vision HEVC"
        default: fourCC
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        f.zeroFormattingBehavior = .pad
        return f.string(from: seconds) ?? "–"
    }
}
