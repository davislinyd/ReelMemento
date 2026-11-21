import CoreVideo
import Foundation

/// A geographic position as recorded by the source. `rawISO6709` keeps the exact source string so
/// it can be written back unchanged.
struct GeoLocation: Codable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var rawISO6709: String?
}

/// 2×3 affine transform stored as plain numbers so the snapshot stays Codable/Sendable.
struct AffineTransformValue: Codable, Hashable, Sendable {
    var a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double

    static let identity = AffineTransformValue(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
}

struct VideoTrackInfo: Codable, Hashable, Sendable {
    var codec: String                 // FourCC, e.g. "hvc1"
    var naturalWidth: Int
    var naturalHeight: Int
    var displayWidth: Int
    var displayHeight: Int
    var rotationDegrees: Int          // 0, 90, 180, 270 (clockwise display rotation)
    var transform: AffineTransformValue
    var nominalFrameRate: Double
    var minFrameDurationSeconds: Double?
    var estimatedDataRate: Double     // bits per second, 0 if unknown
    var colorPrimaries: String?
    var transferFunction: String?
    var yCbCrMatrix: String?
    var isHDR: Bool
    var isDolbyVision: Bool
    /// Luma bit depth when the format records it (HEVC `hvcC` or the format extension).
    var bitDepth: Int? = nil
    /// Dolby Vision configuration record (`dvcC`/`dvvC`), when present.
    var dolbyVision: DolbyVisionConfig? = nil

    var isHLG: Bool { transferFunction == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) }
    var isPQ: Bool { transferFunction == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) }

    /// e.g. "HLG · BT.2020 · 10-bit · Dolby Vision 8.4" — used in reports.
    var dynamicRangeDescription: String {
        var parts: [String] = [isHLG ? "HLG" : (isPQ ? "PQ" : "SDR")]
        if let colorPrimaries { parts.append(colorPrimaries.replacingOccurrences(of: "ITU_R_", with: "BT.")) }
        if let bitDepth { parts.append("\(bitDepth)-bit") }
        if let dolbyVision { parts.append("Dolby Vision \(dolbyVision.profile).\(dolbyVision.compatibilityID)") }
        return parts.joined(separator: " · ")
    }
}

/// Parsed Dolby Vision decoder configuration record (ETSI GS CCM 001 / Dolby spec).
struct DolbyVisionConfig: Codable, Hashable, Sendable {
    var profile: Int
    var level: Int
    var rpuPresent: Bool
    var compatibilityID: Int      // 4 = HLG-compatible base layer (iPhone profile 8.4)

    init(profile: Int, level: Int, rpuPresent: Bool, compatibilityID: Int) {
        self.profile = profile; self.level = level; self.rpuPresent = rpuPresent; self.compatibilityID = compatibilityID
    }

    init?(record data: Data) {
        guard data.count >= 5 else { return nil }
        let b = [UInt8](data.prefix(5))
        profile = Int(b[2] >> 1)
        level = Int((b[2] & 0x01) << 5 | (b[3] >> 3))
        rpuPresent = (b[3] & 0x04) != 0
        compatibilityID = Int(b[4] >> 4)
    }

    /// Profile 8.4: HEVC base layer that is plain HLG, so it can be re-encoded as HLG.
    var isHLGCompatible: Bool { profile == 8 && compatibilityID == 4 }
}

struct AudioTrackInfo: Codable, Hashable, Sendable {
    var formatID: String              // FourCC, e.g. "aac "
    var channelCount: Int
    var sampleRate: Double
}

/// One metadata item exactly as read from the file (all formats, not only `commonMetadata`).
struct RawMetadataItem: Codable, Hashable, Sendable {
    var scope: String                 // "asset", "videoTrack", "audioTrack"
    var keySpace: String?
    var identifier: String?           // AVMetadataIdentifier raw value
    var dataType: String?
    var extendedLanguageTag: String?
    var locale: String?
    var stringValue: String?
    var numberValue: Double?
    var dateValue: Date?
    var dataLength: Int?              // for binary values we keep only the size

    var isSensitive: Bool {
        guard let identifier else { return false }
        return identifier.localizedCaseInsensitiveContains("location") || identifier.contains("©xyz")
    }
}

/// Properties of a Photos library asset (domain A). Distinct from file metadata (domain B).
struct PhotosProperties: Codable, Hashable, Sendable {
    var localIdentifier: String
    var creationDate: Date?
    var location: GeoLocation?
    var isFavorite: Bool
    var pixelWidth: Int
    var pixelHeight: Int
    var duration: Double
    var mediaSubtypesRawValue: UInt
    var hasAdjustments: Bool
    var originalFilename: String?
    var albumIdentifiers: [String]
}

/// Structured, JSON-exportable description of a source or output video taken at one point in time.
struct MetadataSnapshot: Codable, Hashable, Sendable {
    var capturedAt: Date
    var sourceAssetIdentifier: String?
    var filename: String?
    var containerType: String?
    var fileSize: Int64?

    var captureDate: Date?
    /// Exact source string (e.g. "2025-08-15T14:30:00+0800").
    var captureDateRaw: String?
    /// Only set when the source string explicitly recorded an offset. Never inferred.
    var captureUTCOffsetSeconds: Int?
    var location: GeoLocation?
    /// Exact source location string, kept even if it could not be parsed (so loss is still detectable).
    var locationRaw: String?
    var make: String?
    var model: String?
    var software: String?

    var durationSeconds: Double
    var video: VideoTrackInfo?
    var videoTrackCount: Int
    var audioTracks: [AudioTrackInfo]
    var timedMetadataTrackCount: Int
    var otherTrackCount: Int

    var metadataItems: [RawMetadataItem]
    var photos: PhotosProperties?
    /// Per-track detail of the timed metadata tracks (nil in reports written before it existed).
    var timedMetadataTracks: [TimedMetadataTrackInfo]? = nil
}

/// A timed metadata track (e.g. iPhone `mebx` camera data). The digest covers every sample's
/// presentation time, duration and payload bytes, so two tracks with the same digest are identical.
struct TimedMetadataTrackInfo: Codable, Hashable, Sendable {
    var formatSubtype: String
    var identifiers: [String]
    var sampleCount: Int
    var payloadBytes: Int
    var digest: String
    /// Digest over payload bytes only (nil in older reports); tells content and timing differences apart.
    var payloadDigest: String? = nil
    var firstTime: Double? = nil
    var endTime: Double? = nil
    /// Linked to the video track with a `cdsc` (content describes) reference.
    var describesVideo: Bool

    var label: String { identifiers.joined(separator: ", ") }
}

extension MetadataSnapshot {
    /// Copy that is safe to export: GPS values and location metadata items are removed.
    func sanitized() -> MetadataSnapshot {
        var copy = self
        copy.location = location.map { _ in GeoLocation(latitude: 0, longitude: 0, altitude: nil, rawISO6709: "<redacted>") }
        copy.locationRaw = locationRaw.map { _ in "<redacted>" }
        copy.metadataItems = metadataItems.map { item in
            guard item.isSensitive else { return item }
            var redacted = item
            redacted.stringValue = "<redacted>"
            redacted.numberValue = nil
            return redacted
        }
        if var photos = copy.photos {
            photos.location = photos.location.map { _ in GeoLocation(latitude: 0, longitude: 0, altitude: nil, rawISO6709: "<redacted>") }
            copy.photos = photos
        }
        return copy
    }
}
