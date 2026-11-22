import Foundation
import Photos

/// Copies the ORIGINAL video resource of a Photos asset to a local file.
///
/// Representation policy (prompt §6.3): only `PHAssetResourceType.video` — the original capture —
/// is used. Assets with edits (`.fullSizeVideo` / `.adjustmentData`) are rejected in this version
/// rather than guessing which representation the user expects. Preview/proxy renditions from
/// PHImageManager are never used as a source.
struct AssetResourceLoader: Sendable {

    static func isEdited(_ resources: [PHAssetResource]) -> Bool {
        resources.contains { $0.type == .fullSizeVideo || $0.type == .adjustmentData }
    }

    struct ExportedOriginal: Sendable {
        var fileURL: URL
        var originalFilename: String
        var uniformTypeIdentifier: String
    }

    /// - Parameter progress: iCloud download progress 0…1 (only reported when a download happens).
    func exportOriginal(assetID: String, to directory: URL,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> ExportedOriginal {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw ReelMementoError.sourceMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        if Self.isEdited(resources) { throw ReelMementoError.editedAssetUnsupported }
        guard let resource = resources.first(where: { $0.type == .video }) else { throw ReelMementoError.sourceMissing }

        let ext = (resource.originalFilename as NSString).pathExtension
        let fileURL = directory.appendingPathComponent("source").appendingPathExtension(ext.isEmpty ? "mov" : ext)
        try? FileManager.default.removeItem(at: fileURL)
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw ReelMementoError.exportFailed("cannot create \(fileURL.lastPathComponent)")
        }
        let sink = try ChunkSink(url: fileURL)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true   // iCloud Photos originals must be downloadable
        options.progressHandler = { progress($0) }

        let manager = PHAssetResourceManager.default()
        let requestID = RequestIDBox()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                        if !sink.write(data) { requestID.cancel(on: manager) }
                    }, completionHandler: { error in
                        if let writeError = sink.writeError {
                            continuation.resume(throwing: ReelMementoError.exportFailed(writeError))
                        } else if let error {
                            continuation.resume(throwing: Self.map(error))
                        } else {
                            continuation.resume()
                        }
                    })
                    requestID.set(id)
                }
            } onCancel: {
                requestID.cancel(on: manager)
            }
            try sink.close()
        } catch {
            try? sink.close()
            try? FileManager.default.removeItem(at: fileURL)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return ExportedOriginal(fileURL: fileURL, originalFilename: resource.originalFilename,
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

    private static func map(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == PHPhotosErrorDomain, ns.code == PHPhotosError.networkAccessRequired.rawValue {
            return ReelMementoError.networkUnavailable
        }
        if ns.domain == NSURLErrorDomain { return ReelMementoError.networkUnavailable }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSUserCancelledError { return CancellationError() }
        return ReelMementoError.iCloudDownloadFailed("\(ns.domain) \(ns.code)")
    }
}

/// Streams PhotoKit data chunks to disk (never holds the whole video in memory).
private final class ChunkSink: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var error: String?

    init(url: URL) throws { handle = try FileHandle(forWritingTo: url) }

    var writeError: String? { lock.withLock { error } }

    func write(_ data: Data) -> Bool {
        lock.withLock {
            guard error == nil else { return false }
            do { try handle.write(contentsOf: data); return true } catch {
                self.error = error.localizedDescription
                return false
            }
        }
    }

    func close() throws { try lock.withLock { try handle.close() } }
}

private final class RequestIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHAssetResourceDataRequestID?
    private var cancelled = false

    func set(_ newID: PHAssetResourceDataRequestID) {
        let cancelNow = lock.withLock { () -> Bool in id = newID; return cancelled }
        if cancelNow { PHAssetResourceManager.default().cancelDataRequest(newID) }
    }

    func cancel(on manager: PHAssetResourceManager) {
        let current = lock.withLock { () -> PHAssetResourceDataRequestID? in cancelled = true; return id }
        if let current { manager.cancelDataRequest(current) }
    }
}
