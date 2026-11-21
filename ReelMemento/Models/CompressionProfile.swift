import Foundation

/// Output resolution preset. Limits are expressed as (long edge, short edge) of the *display* size,
/// so portrait and landscape sources are treated symmetrically.
enum ResolutionPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case original
    case p2160
    case p1440
    case p1080
    case p720
    case p540

    var id: String { rawValue }

    /// Maximum display dimensions; `nil` means keep the source resolution.
    var maxEdges: (long: Int, short: Int)? {
        switch self {
        case .original: nil
        case .p2160: (3840, 2160)
        case .p1440: (2560, 1440)
        case .p1080: (1920, 1080)
        case .p720: (1280, 720)
        case .p540: (960, 540)
        }
    }
}

enum OutputCodec: String, Codable, CaseIterable, Sendable, Identifiable {
    case hevc
    case h264

    var id: String { rawValue }

    /// FourCC as it appears in the output track's format description.
    var fourCCs: Set<String> {
        switch self {
        case .hevc: ["hvc1", "hev1"]
        case .h264: ["avc1", "avc3"]
        }
    }
}

/// Trades file size for picture quality by scaling the bits-per-pixel target.
enum QualityLevel: String, Codable, CaseIterable, Sendable, Identifiable {
    case high
    case standard
    case compact

    var id: String { rawValue }

    var bitrateMultiplier: Double {
        switch self {
        case .high: 1.4
        case .standard: 1.0
        case .compact: 0.7
        }
    }
}

struct CompressionProfile: Codable, Hashable, Sendable {
    var resolution: ResolutionPreset
    var codec: OutputCodec
    var quality: QualityLevel
    var strictMode: Bool
    /// Best-effort Photos properties copied onto the new asset.
    var preserveFavorite: Bool
    var preserveAlbums: Bool

    static let `default` = CompressionProfile(
        resolution: .p1080, codec: .hevc, quality: .standard, strictMode: true,
        preserveFavorite: true, preserveAlbums: true
    )
}

extension CompressionProfile {
    /// Jobs persisted before `quality` existed decode as `.standard` instead of dropping the queue.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decode(ResolutionPreset.self, forKey: .resolution)
        codec = try c.decode(OutputCodec.self, forKey: .codec)
        quality = try c.decodeIfPresent(QualityLevel.self, forKey: .quality) ?? .standard
        strictMode = try c.decode(Bool.self, forKey: .strictMode)
        preserveFavorite = try c.decode(Bool.self, forKey: .preserveFavorite)
        preserveAlbums = try c.decode(Bool.self, forKey: .preserveAlbums)
    }
}
