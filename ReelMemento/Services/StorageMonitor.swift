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

    /// Space a write that ran out of room needs: the estimate, what the partial file already holds, or that
    /// projected over the whole video (once far enough in to be meaningful), whichever is largest.
    static func spaceNeeded(written: Int64, estimated: Int64, fraction: Double) -> Int64 {
        let projected = fraction >= 0.1 ? Int64(Double(written) / fraction) : 0
        return max(estimated, written, projected) + safetyMargin
    }

    /// Stops a long write while some space is left, instead of filling the disk: iOS and other apps need
    /// room too, and the output can be larger than estimated. Reads the capacity only every `interval` calls.
    final class WriteGuard: @unchecked Sendable {
        static let minimumFree: Int64 = 100 * 1024 * 1024

        private let lock = NSLock()
        private let interval: Int
        private let free: @Sendable () -> Int64?
        private var calls = 0
        private var fraction = 0.0
        private var tripFree: Int64?

        init(interval: Int = 30, free: @escaping @Sendable () -> Int64? = { StorageMonitor().freeBytes() }) {
            self.interval = interval
            self.free = free
        }

        /// Free bytes when the guard stopped the write; nil while it hasn't.
        var trippedFree: Int64? { lock.withLock { tripFree } }

        /// Progress of the last write that was let through (or stopped). Kept on every call, so a
        /// disk that fills up between two capacity checks can still be projected.
        var progress: Double { lock.withLock { fraction } }

        /// - Parameter fraction: progress of the write 0…1.
        func hasRoom(fraction: Double) -> Bool {
            lock.withLock {
                guard tripFree == nil else { return false }
                self.fraction = fraction
                calls += 1
                guard calls % interval == 0, let bytes = free(), bytes < Self.minimumFree else { return true }
                tripFree = bytes
                return false
            }
        }
    }

    static func shortfall(required: Int64, ownWrites: Int64, available: Int64?, free: Int64?) -> (required: Int64, available: Int64)? {
        if let available, available < required { return (required, available) }
        if let free, free < ownWrites + safetyMargin { return (ownWrites + safetyMargin, free) }
        return nil
    }
}
