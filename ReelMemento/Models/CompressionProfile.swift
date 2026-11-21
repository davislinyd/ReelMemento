import Foundation

/// Output resolution preset. Limits are expressed as (long edge, short edge) of the *display* size,
/// so portrait and landscape sources are treated symmetrically.
enum ResolutionPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case original
    case p1080
    case p720

    var id: String { rawValue }

    /// Maximum display dimensions; `nil` means keep the source resolution.
    var maxEdges: (long: Int, short: Int)? {
        switch self {
        case .original: nil
        case .p1080: (1920, 1080)
        case .p720: (1280, 720)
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

struct CompressionProfile: Codable, Hashable, Sendable {
    var resolution: ResolutionPreset
    var codec: OutputCodec
    var strictMode: Bool
    /// Best-effort Photos properties copied onto the new asset.
    var preserveFavorite: Bool
    var preserveAlbums: Bool

    static let `default` = CompressionProfile(
        resolution: .p1080, codec: .hevc, strictMode: true,
        preserveFavorite: true, preserveAlbums: true
    )
}
