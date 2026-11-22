import AVFoundation
import Foundation

/// Free-space checks before work starts. Estimates are deliberately conservative but not exact:
/// the true output size is only known after encoding.
struct StorageMonitor: Sendable {
    /// Fixed headroom so the system and Photos are never pushed to zero free space.
    static let safetyMargin: Int64 = 200 * 1024 * 1024

    /// Really free space. Purgeable space (e.g. the iCloud Photos cache) is not included: iOS doesn't
    /// purge it for an app's plain file writes, so those fail with ENOSPC once this runs out.
    func freeBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Free space including purgeable space, for writes that go through the system (Photos).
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

    /// - Parameters:
    ///   - required: everything needed from now on, including what Photos stores (`requiredBytes`).
    ///   - ownWrites: the part this app writes itself into its work dir; it must fit in really free space.
    func ensureSpace(required: Int64, ownWrites: Int64) throws {
        // Unknown capacities don't block: encoding would fail safely.
        if let s = Self.shortfall(required: required, ownWrites: ownWrites, available: availableBytes(), free: freeBytes()) {
            throw ReelMementoError.insufficientStorage(required: s.required, available: s.available)
        }
    }

    /// A write failed because the disk is full. Checks wrapped errors too: AVAssetWriter often reports
    /// a generic AVFoundation error with the POSIX error underneath.
    static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if (ns.domain == AVFoundationErrorDomain && ns.code == AVError.diskFull.rawValue)
            || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) {
            return true
        }
        return (ns.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) ?? false
    }

    static func shortfall(required: Int64, ownWrites: Int64, available: Int64?, free: Int64?) -> (required: Int64, available: Int64)? {
        if let available, available < required { return (required, available) }
        if let free, free < ownWrites + safetyMargin { return (ownWrites + safetyMargin, free) }
        return nil
    }
}
