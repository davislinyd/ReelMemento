import Foundation

/// Free-space checks before work starts. Estimates are deliberately conservative but not exact:
/// the true output size is only known after encoding.
struct StorageMonitor: Sendable {
    /// Fixed headroom so the system and Photos are never pushed to zero free space.
    static let safetyMargin: Int64 = 200 * 1024 * 1024

    func availableBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]) else { return nil }
        return values.volumeAvailableCapacityForImportantUsage
    }

    /// Bytes needed from now on: an optional source download, the encoded output, and the copy
    /// Photos makes when importing it (we keep our file until verification finishes).
    static func requiredBytes(sourceDownload: Int64, estimatedOutput: Int64) -> Int64 {
        sourceDownload + estimatedOutput * 2 + safetyMargin
    }

    /// Pre-download estimate of a source from its duration and resolution (iPhone 4K30 HEVC ≈ 50 Mb/s
    /// upper bound). Used only to refuse obviously impossible jobs early.
    static func estimatedSourceBytes(duration: TimeInterval, longEdge: Int) -> Int64 {
        let mbps: Double = longEdge >= 3840 ? 60 : longEdge >= 1920 ? 25 : 12
        return Int64(duration * mbps * 1_000_000 / 8)
    }

    /// Space the source takes before transcoding. The original is read in place from the Photos
    /// library, so only an iCloud-only original needs room (PhotoKit downloads it into the library).
    static func sourceDownloadBytes(localSize: Int64?, estimate: Int64) -> Int64 {
        localSize == nil ? estimate : 0
    }

    static func estimatedOutputBytes(duration: TimeInterval, bitrate: Int) -> Int64 {
        // +20 % for audio, container overhead and encoder variance.
        Int64(duration * Double(bitrate) / 8 * 1.2) + 2 * 1024 * 1024
    }

    func ensureSpace(required: Int64) throws {
        guard let available = availableBytes() else { return }   // unknown → don't block, encoding will fail safely
        if available < required {
            throw ReelMementoError.insufficientStorage(required: required, available: available)
        }
    }
}
