import AVFoundation
import Foundation

/// Decides which source metadata items are written into the output QuickTime movie.
///
/// The original `AVMetadataItem` objects are handed to the writer unchanged (identifier, value,
/// data type, locale and extended language tag all preserved) instead of being re-created as
/// strings. Every source item receives a `MetadataWriteDecision`; nothing is dropped silently.
struct MetadataWriter: Sendable {

    /// Not Sendable (AVMetadataItem isn't); created and consumed inside one transcoding task.
    struct Plan {
        var assetItems: [AVMetadataItem]
        var videoTrackItems: [AVMetadataItem]
        var audioTrackItems: [[AVMetadataItem]]
        var decisions: [MetadataWriteDecision]
    }

    /// Key spaces natively stored by a QuickTime movie.
    static let compatibleKeySpaces: Set<AVMetadataKeySpace> = [.quickTimeMetadata, .quickTimeUserData]

    /// Timed metadata tracks are copied unless they mark a Live Photo still frame or carry the
    /// pairing identifier. `live-photo-info` is recorded in every iPhone video and does not pair.
    static func timedTrackExclusionReason(identifiers: [String]) -> String? {
        for id in identifiers.map({ $0.lowercased() }) {
            if id.contains("still-image-time") || id.contains("com.apple.quicktime.content.identifier") {
                return "Live Photo still-frame marker; it does not apply to a standalone compressed video."
            }
        }
        return nil
    }

    /// Identifiers that must not be copied, with the reason reported to the user.
    static func exclusionReason(for identifier: String) -> String? {
        let lower = identifier.lowercased()
        if lower.contains("com.apple.quicktime.content.identifier") {
            return "Live Photo pairing identifier; copying it would link the new video to the original still photo."
        }
        if lower.contains("com.apple.quicktime.live-photo") || lower.contains("still-image-time") {
            return "Live Photo specific metadata does not apply to a standalone compressed video."
        }
        // Encoder / tool stamps describe the old encode and are expected to change (prompt §3.1).
        if lower.hasSuffix("/%a9too") || lower.hasSuffix("/%a9enc") || lower.hasSuffix("/encoder")
            || lower.hasSuffix("/©too") || lower.hasSuffix("/©enc") {
            return "Encoder-specific detail; the new file is produced by a different encoder."
        }
        return nil
    }

    func plan(for asset: AVAsset) async throws -> Plan {
        var decisions: [MetadataWriteDecision] = []

        var assetSource: [AVMetadataItem] = []
        for format in try await asset.load(.availableMetadataFormats) {
            assetSource += try await asset.loadMetadata(for: format)
        }
        let assetItems = await filter(assetSource, scope: "asset", decisions: &decisions)

        var videoItems: [AVMetadataItem] = []
        var audioItems: [[AVMetadataItem]] = []
        for track in try await asset.load(.tracks) {
            var items: [AVMetadataItem] = []
            for format in try await track.load(.availableMetadataFormats) {
                items += try await track.loadMetadata(for: format)
            }
            switch track.mediaType {
            case .video where videoItems.isEmpty:
                videoItems = await filter(items, scope: "videoTrack", decisions: &decisions)
            case .audio:
                audioItems.append(await filter(items, scope: "audioTrack", decisions: &decisions))
            default:
                for item in items {
                    decisions.append(.init(scope: "otherTrack", identifier: item.identifier?.rawValue ?? "unknown",
                                           disposition: .incompatible,
                                           reason: "Track type is not recreated by the transcoder."))
                }
            }
        }
        return Plan(assetItems: assetItems, videoTrackItems: videoItems, audioTrackItems: audioItems, decisions: decisions)
    }

    private func filter(_ items: [AVMetadataItem], scope: String, decisions: inout [MetadataWriteDecision]) async -> [AVMetadataItem] {
        var kept: [AVMetadataItem] = []
        for item in items {
            let id = item.identifier?.rawValue ?? "unknown"
            if let reason = Self.exclusionReason(for: id) {
                decisions.append(.init(scope: scope, identifier: id, disposition: .intentionallyExcluded, reason: reason))
                continue
            }
            guard let keySpace = item.keySpace, Self.compatibleKeySpaces.contains(keySpace) else {
                decisions.append(.init(scope: scope, identifier: id, disposition: .incompatible,
                                       reason: "Key space \(item.keySpace?.rawValue ?? "nil") is not native to QuickTime movies."))
                continue
            }
            // Make sure the value is loaded before the writer reads it synchronously.
            guard (try? await item.load(.value)) != nil else {
                decisions.append(.init(scope: scope, identifier: id, disposition: .unavailableThroughPublicAPI,
                                       reason: "Value could not be loaded through AVFoundation."))
                continue
            }
            kept.append(item)
            decisions.append(.init(scope: scope, identifier: id, disposition: .written, reason: nil))
        }
        return kept
    }
}
