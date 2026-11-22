import Foundation
import Observation

/// File size of one video's original. `isEstimate` is true when the original is not on this
/// device (iCloud only): PhotoKit has no public size property, so the value is derived from
/// duration and resolution and must always be shown as an estimate.
struct VideoSizeInfo: Codable, Hashable, Sendable {
    var bytes: Int64
    var isEstimate: Bool
    var modificationDate: Date?
}

/// Measures and caches original file sizes for the Library. Sizes are read from the local
/// original file (network access off, nothing is downloaded); results persist in Caches.
/// A cached size, measured or estimated, is reused until Photos reports a newer modification date:
/// an unchanged video cannot change size, so it is never measured twice.
@MainActor
@Observable
final class VideoSizeIndex {
    private(set) var sizes: [String: VideoSizeInfo]
    /// Videos still waiting to be measured in the current scan.
    private(set) var pending = 0

    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private var scan: Task<Void, Never>?

    init(library: PhotoLibraryService, cacheURL: URL? = VideoSizeIndex.defaultCacheURL) {
        self.library = library
        self.cacheURL = cacheURL
        self.sizes = cacheURL.map(Self.loadCache) ?? [:]
    }

    nonisolated static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("video_sizes.json")
    }

    func refresh(_ assets: [VideoAsset]) {
        scan?.cancel()
        let stale = assets.filter { Self.needsMeasurement(sizes[$0.id], for: $0) }
        pending = stale.count
        guard !stale.isEmpty else { return }
        scan = Task { [library] in
            await withTaskGroup(of: (String, VideoSizeInfo).self) { group in
                var next = stale.makeIterator()
                for _ in 0..<4 {
                    guard let asset = next.next() else { break }
                    group.addTask { await Self.measure(asset, library) }
                }
                var batch: [String: VideoSizeInfo] = [:]
                while let (id, info) = await group.next() {
                    batch[id] = info
                    if Task.isCancelled { group.cancelAll(); break }
                    if let asset = next.next() { group.addTask { await Self.measure(asset, library) } }
                    // Publish in batches so the grid does not re-sort after every single video.
                    if batch.count >= 25 { commit(&batch) }
                }
                // A cancelled scan keeps what it measured but must not touch `pending`, which now
                // belongs to the newer scan.
                commit(&batch, updatingPending: !Task.isCancelled)
            }
        }
    }

    /// Publishes a batch and saves the cache right away, so sizes measured before the app is
    /// suspended or quit are not measured again on the next launch.
    private func commit(_ batch: inout [String: VideoSizeInfo], updatingPending: Bool = true) {
        guard !batch.isEmpty else { return }
        sizes.merge(batch) { $1 }
        if updatingPending { pending = max(0, pending - batch.count) }
        batch.removeAll()
        if let cacheURL { Self.saveCache(sizes, to: cacheURL) }
    }

    /// Stores the original's real size read by the details screen or a conversion, so an estimate is
    /// replaced once the original has been on the device. Only an existing entry is updated and it keeps
    /// its modification date, so a video that has changed since is still re-measured by the next scan.
    func recordMeasured(_ bytes: Int64, for id: String) {
        guard var info = sizes[id], info.isEstimate || info.bytes != bytes else { return }
        info.bytes = bytes
        info.isEstimate = false
        sizes[id] = info
        if let cacheURL { Self.saveCache(sizes, to: cacheURL) }
    }

    nonisolated static func needsMeasurement(_ info: VideoSizeInfo?, for asset: VideoAsset) -> Bool {
        guard let info else { return true }
        return info.modificationDate != asset.modificationDate
    }

    private nonisolated static func measure(_ asset: VideoAsset, _ library: PhotoLibraryService) async -> (String, VideoSizeInfo) {
        if let bytes = await library.localOriginalFileSize(for: asset.id) {
            return (asset.id, VideoSizeInfo(bytes: bytes, isEstimate: false, modificationDate: asset.modificationDate))
        }
        return (asset.id, VideoSizeInfo(bytes: estimate(asset), isEstimate: true, modificationDate: asset.modificationDate))
    }

    /// iPhone camera defaults (HEVC, 30 fps) in MB per minute. 60 fps or H.264 recordings are larger,
    /// so this underestimates them.
    nonisolated static func estimate(_ asset: VideoAsset) -> Int64 {
        let megabytesPerMinute: Double = switch asset.resolutionClass {
        case .uhd4K: 170
        case .fullHD: 60
        case .hd: 40
        case .sd: 20
        }
        return Int64(asset.duration / 60 * megabytesPerMinute * 1_000_000)
    }

    nonisolated static func loadCache(_ url: URL) -> [String: VideoSizeInfo] {
        guard let data = try? Data(contentsOf: url),
              let sizes = try? JSONDecoder().decode([String: VideoSizeInfo].self, from: data) else { return [:] }
        return sizes
    }

    nonisolated static func saveCache(_ sizes: [String: VideoSizeInfo], to url: URL) {
        guard let data = try? JSONEncoder().encode(sizes) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
