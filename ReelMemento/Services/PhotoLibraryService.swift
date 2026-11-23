import AVFoundation
import Photos
import PhotosUI
import UIKit

/// PhotoKit access: authorization, discovery and property reads. Public APIs only — no KVC,
/// no private keys (e.g. file size is intentionally not read from undocumented properties).
struct PhotoLibraryService: Sendable {

    func authorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Re-opens the system picker that lets the user change a Limited selection.
    @MainActor
    func presentLimitedLibraryPicker() {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
    }

    /// All videos visible to the app (respects Limited access automatically).
    func fetchVideos(newestFirst: Bool = true, restrictTo identifiers: Set<String>? = nil) -> [VideoAsset] {
        videos(in: videoFetchResult(newestFirst: newestFirst, restrictTo: identifiers))
    }

    /// The fetch behind `fetchVideos`, kept by the Library to tell which Photos changes concern it.
    func videoFetchResult(newestFirst: Bool = true, restrictTo identifiers: Set<String>? = nil) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: !newestFirst)]
        if let identifiers {
            return PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: options)
        }
        return PHAsset.fetchAssets(with: .video, options: options)
    }

    func videos(in result: PHFetchResult<PHAsset>) -> [VideoAsset] {
        var assets: [VideoAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .video { assets.append(VideoAsset(asset: asset)) }
        }
        return assets
    }

    func asset(for identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }

    /// Identifiers among `ids` that still exist and are visible to the app. Hidden assets count as
    /// existing; assets in Recently Deleted do not.
    func existingIdentifiers(_ ids: [String]) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        var found: Set<String> = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options).enumerateObjects { asset, _, _ in
            found.insert(asset.localIdentifier)
        }
        return found
    }

    /// Moves the assets to Recently Deleted. iOS asks the user to confirm; cancelling throws
    /// `PHPhotosError.userCancelled`.
    func deleteAssets(_ ids: [String]) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }

    /// Photos-library properties (domain A) for one asset.
    func photosProperties(for identifier: String) -> PhotosProperties? {
        guard let asset = asset(for: identifier) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .video }
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        var albumIDs: [String] = []
        albums.enumerateObjects { c, _, _ in albumIDs.append(c.localIdentifier) }
        return PhotosProperties(
            localIdentifier: asset.localIdentifier,
            creationDate: asset.creationDate,
            location: asset.location.map {
                GeoLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                            altitude: $0.verticalAccuracy >= 0 ? $0.altitude : nil, rawISO6709: nil)
            },
            isFavorite: asset.isFavorite,
            pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
            duration: asset.duration,
            mediaSubtypesRawValue: asset.mediaSubtypes.rawValue,
            hasAdjustments: AssetResourceLoader.isEdited(resources),
            originalFilename: original?.originalFilename,
            albumIdentifiers: albumIDs
        )
    }

    /// Original-resource info available without downloading (filename, UTI).
    func originalResourceInfo(for identifier: String) -> (filename: String, uti: String)? {
        guard let asset = asset(for: identifier),
              let r = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) else { return nil }
        return (r.originalFilename, r.uniformTypeIdentifier)
    }

    /// DEBUG only: `-RMSimulateICloudOnly YES` treats every original as not on this device, so the
    /// iCloud-only UI can be exercised with local synthetic fixtures. Compression is unaffected.
    static var simulatesICloudOnly: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "RMSimulateICloudOnly")
        #else
        false
        #endif
    }

    /// Loads the *original* (unedited) video as an AVAsset for the details screen.
    /// Network access is off: details never trigger an iCloud download implicitly.
    func originalAVAsset(for identifier: String) async -> AVAsset? {
        if Self.simulatesICloudOnly { return nil }
        guard let asset = asset(for: identifier) else { return nil }
        let options = PHVideoRequestOptions()
        options.version = .original
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                nonisolated(unsafe) let result = avAsset
                continuation.resume(returning: result)
            }
        }
    }

    /// Size of the original file when it is stored on this device; nil when it is only in iCloud.
    func localOriginalFileSize(for identifier: String) async -> Int64? {
        guard let url = (await originalAVAsset(for: identifier) as? AVURLAsset)?.url else { return nil }
        return FileManager.default.fileSize(at: url)
    }

    /// Player item for the original. Network access is allowed, so call this only after the user
    /// explicitly chose to stream an original that is stored in iCloud.
    func streamingPlayerItem(for identifier: String) async -> AVPlayerItem? {
        guard let asset = asset(for: identifier) else { return nil }
        let options = PHVideoRequestOptions()
        options.version = .original
        options.deliveryMode = .automatic
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                nonisolated(unsafe) let result = item
                continuation.resume(returning: result)
            }
        }
    }
}
