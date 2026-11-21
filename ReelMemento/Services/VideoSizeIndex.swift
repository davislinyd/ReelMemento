import AVFoundation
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
@MainActor
@Observable
final class VideoSizeIndex {
    private(set) var sizes: [String: VideoSizeInfo]
    /// Videos still waiting to be measured in the current scan.
    private(set) var pending = 0

    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private var scan: Task<Void, Never>?
    /// Estimates are re-checked once per launch, in case the original has since been downloaded.
    @ObservationIgnored private var recheckedEstimates: Set<String> = []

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
        let stale = assets.filter {
            Self.needsMeasurement(sizes[$0.id], for: $0, estimateRechecked: recheckedEstimates.contains($0.id))
        }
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
                    if Task.isCancelled { group.cancelAll(); break }
                    batch[id] = info
                    if let asset = next.next() { group.addTask { await Self.measure(asset, library) } }
                    // Publish in batches so the grid does not re-sort after every single video.
                    if batch.count >= 25 { commit(&batch) }
                }
                // A cancelled scan must not touch `pending`, which now belongs to the newer scan.
                if !Task.isCancelled { commit(&batch) }
            }
            if let cacheURL { Self.saveCache(sizes, to: cacheURL) }
        }
    }

    private func commit(_ batch: inout [String: VideoSizeInfo]) {
        guard !batch.isEmpty else { return }
        for (id, info) in batch {
            sizes[id] = info
            if info.isEstimate { recheckedEstimates.insert(id) }
        }
        pending = max(0, pending - batch.count)
        batch.removeAll()
    }

    nonisolated static func needsMeasurement(_ info: VideoSizeInfo?, for asset: VideoAsset,
                                             estimateRechecked: Bool) -> Bool {
        guard let info else { return true }
        if info.modificationDate != asset.modificationDate { return true }
        return info.isEstimate && !estimateRechecked
    }

    private nonisolated static func measure(_ asset: VideoAsset, _ library: PhotoLibraryService) async -> (String, VideoSizeInfo) {
        if let url = (await library.originalAVAsset(for: asset.id) as? AVURLAsset)?.url,
           let bytes = FileManager.default.fileSize(at: url) {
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
