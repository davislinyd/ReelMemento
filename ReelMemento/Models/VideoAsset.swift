import Foundation
import Photos

/// Lightweight, Sendable view of a Photos video for list display. Only public PHAsset properties
/// are used; file size is not available without downloading the resource, so it is not shown here.
struct VideoAsset: Identifiable, Hashable, Sendable {
    let id: String              // PHAsset.localIdentifier
    let creationDate: Date?
    let duration: TimeInterval
    let pixelWidth: Int
    let pixelHeight: Int
    let isFavorite: Bool
    let hasLocation: Bool
    let mediaSubtypesRawValue: UInt

    init(asset: PHAsset) {
        id = asset.localIdentifier
        creationDate = asset.creationDate
        duration = asset.duration
        pixelWidth = asset.pixelWidth
        pixelHeight = asset.pixelHeight
        isFavorite = asset.isFavorite
        hasLocation = asset.location != nil
        mediaSubtypesRawValue = asset.mediaSubtypes.rawValue
    }

    var longEdge: Int { max(pixelWidth, pixelHeight) }
    var shortEdge: Int { min(pixelWidth, pixelHeight) }

    var resolutionClass: ResolutionClass {
        switch shortEdge {
        case 2160...: .uhd4K
        case 1080..<2160: .fullHD
        case 720..<1080: .hd
        default: .sd
        }
    }

    var mediaSubtypes: PHAssetMediaSubtype { PHAssetMediaSubtype(rawValue: mediaSubtypesRawValue) }
}

enum ResolutionClass: String, CaseIterable, Sendable, Identifiable {
    case uhd4K, fullHD, hd, sd
    var id: String { rawValue }
    var label: String {
        switch self {
        case .uhd4K: "4K"
        case .fullHD: "1080p"
        case .hd: "720p"
        case .sd: "SD"
        }
    }
}
