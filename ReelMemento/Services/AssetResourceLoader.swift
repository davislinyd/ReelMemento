import AVFoundation
import Foundation
import Photos

/// Opens the ORIGINAL video of a Photos asset in place, without copying it.
///
/// Representation policy (prompt §6.3): only `PHAssetResourceType.video` — the original capture —
/// is used. Assets with edits (`.fullSizeVideo` / `.adjustmentData`) are rejected in this version
/// rather than guessing which representation the user expects. PhotoKit hands out the library's own
/// file for the original; before it is used it is proven byte-identical to the `.video` resource, so
/// a preview/proxy rendition can never become the source.
struct AssetResourceLoader: Sendable {

    static func isEdited(_ resources: [PHAssetResource]) -> Bool {
        resources.contains { $0.type == .fullSizeVideo || $0.type == .adjustmentData }
    }

    struct OriginalFile: Sendable {
        /// Inside the Photos library: read only, never modified or deleted.
        var fileURL: URL
        var originalFilename: String
        var uniformTypeIdentifier: String
    }

    /// - Parameters:
    ///   - allowNetwork: download an iCloud-only original into the Photos library first.
    ///   - progress: iCloud download progress 0…1 (only reported when a download happens).
    func openOriginal(assetID: String, allowNetwork: Bool = true,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> OriginalFile {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw ReelMementoError.sourceMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        if Self.isEdited(resources) { throw ReelMementoError.editedAssetUnsupported }
        guard let resource = resources.first(where: { $0.type == .video }) else { throw ReelMementoError.sourceMissing }

        let url = try await Self.requestOriginalURL(asset: asset, allowNetwork: allowNetwork, progress: progress)
        try await Self.verifyIdentical(fileURL: url, resource: resource)
        return OriginalFile(fileURL: url, originalFilename: resource.originalFilename,
                            uniformTypeIdentifier: resource.uniformTypeIdentifier)
    }

    /// Exports the video resource of a newly created asset for Level-2 file verification.
    func exportImportedResource(assetID: String, to directory: URL) async throws -> URL {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) else {
            throw ReelMementoError.photosVerificationFailed("imported asset has no video resource")
        }
        let url = directory.appendingPathComponent("imported.mov")
        try? FileManager.default.removeItem(at: url)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        return url
    }

    // PhotoKit calls back on its own queues: these helpers must stay nonisolated.

    private nonisolated static func requestOriginalURL(asset: PHAsset, allowNetwork: Bool,
                                                       progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let options = PHVideoRequestOptions()
        options.version = .original
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = allowNetwork   // iCloud Photos originals must be downloadable
        options.progressHandler = { value, _, _, _ in progress(value) }

        let manager = PHImageManager.default()
        let requestID = RequestIDBox { manager.cancelImageRequest($0) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let id = manager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                    if (info?[PHImageCancelledKey] as? Bool) == true {
                        continuation.resume(throwing: CancellationError())
                    } else if let url = (avAsset as? AVURLAsset)?.url, url.isFileURL {
                        continuation.resume(returning: url)
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        continuation.resume(throwing: map(error))
                    } else if avAsset == nil {
                        continuation.resume(throwing: allowNetwork ? ReelMementoError.iCloudDownloadFailed("no asset")
                                                                   : ReelMementoError.networkUnavailable)
                    } else {
                        continuation.resume(throwing: ReelMementoError.exportFailed("original is not a single file"))
                    }
                }
                requestID.set(id)
            }
        } onCancel: {
            requestID.cancel()
        }
    }

    /// Streams the `.video` resource (local by now, no network) and compares it byte for byte with the
    /// file PhotoKit returned. Constant memory, no disk writes.
    private nonisolated static func verifyIdentical(fileURL: URL, resource: PHAssetResource) async throws {
        let comparer = try ChunkComparer(url: fileURL)
        defer { comparer.close() }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let manager = PHAssetResourceManager.default()
        let requestID = RequestIDBox { manager.cancelDataRequest($0) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                    if !comparer.compare(data) { requestID.cancel() }
                }, completionHandler: { error in
                    if let mismatch = comparer.mismatch ?? (error == nil ? comparer.checkAtEnd() : nil) {
                        continuation.resume(throwing: ReelMementoError.exportFailed("original file differs from resource: \(mismatch)"))
                    } else if let error {
                        continuation.resume(throwing: map(error))
                    } else {
                        continuation.resume()
                    }
                })
                requestID.set(id)
            }
        } onCancel: {
            requestID.cancel()
        }
    }

    private nonisolated static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == PHPhotosErrorDomain, ns.code == PHPhotosError.networkAccessRequired.rawValue {
            return ReelMementoError.networkUnavailable
        }
        if ns.domain == NSURLErrorDomain { return ReelMementoError.networkUnavailable }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSUserCancelledError { return CancellationError() }
        return ReelMementoError.iCloudDownloadFailed("\(ns.domain) \(ns.code)")
    }
}

/// Compares PhotoKit data chunks with a file read in step (never holds the whole video in memory).
private final class ChunkComparer: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var offset: Int64 = 0
    private var failure: String?

    init(url: URL) throws { handle = try FileHandle(forReadingFrom: url) }

    var mismatch: String? { lock.withLock { failure } }

    func compare(_ data: Data) -> Bool {
        lock.withLock {
            guard failure == nil else { return false }
            do {
                let fileBytes = try handle.read(upToCount: data.count) ?? Data()
                guard fileBytes == data else {
                    failure = "bytes differ near offset \(offset)"
                    return false
                }
                offset += Int64(data.count)
                return true
            } catch {
                failure = "read failed at offset \(offset): \(error.localizedDescription)"
                return false
            }
        }
    }

    /// The file must not be longer than the resource.
    func checkAtEnd() -> String? {
        lock.withLock {
            let extra = (try? handle.read(upToCount: 1)) ?? nil
            return (extra?.isEmpty ?? true) ? nil : "file is longer than the resource (\(offset) bytes)"
        }
    }

    func close() { lock.withLock { try? handle.close() } }
}

private final class RequestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: Int32?
    private var cancelled = false
    private let cancelRequest: @Sendable (Int32) -> Void

    init(cancel: @escaping @Sendable (Int32) -> Void) { cancelRequest = cancel }

    func set(_ newID: Int32) {
        let cancelNow = lock.withLock { () -> Bool in id = newID; return cancelled }
        if cancelNow { cancelRequest(newID) }
    }

    func cancel() {
        let current = lock.withLock { () -> Int32? in cancelled = true; return id }
        if let current { cancelRequest(current) }
    }
}
