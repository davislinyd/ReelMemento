import Foundation
import os
import Photos

/// Saves a verified output file as a NEW Photos asset. The source asset is never modified.
struct VideoSaveService: Sendable {

    /// - Returns: the new asset's local identifier (from the creation placeholder).
    func save(fileURL: URL, filename: String, sourceAssetID: String, profile: CompressionProfile) async throws -> String {
        guard let source = PHAsset.fetchAssets(withLocalIdentifiers: [sourceAssetID], options: nil).firstObject else {
            throw ReelMementoError.sourceMissing
        }
        // Albums the source belongs to that can accept new content (best effort, independently verified).
        var albums: [PHAssetCollection] = []
        if profile.preserveAlbums {
            PHAssetCollection.fetchAssetCollectionsContaining(source, with: .album, options: nil).enumerateObjects { c, _, _ in
                if c.canPerform(.addContent) { albums.append(c) }
            }
        }
        let creationDate = source.creationDate
        let location = source.location          // copied as the exact CLLocation object
        let favorite = profile.preserveFavorite && source.isFavorite
        let placeholderID = OSAllocatedUnfairLock<String?>(initialState: nil)
        let albumsToAdd = albums

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = filename
                options.shouldMoveFile = false   // keep our copy until Level-2 verification is done
                request.addResource(with: .video, fileURL: fileURL, options: options)
                request.creationDate = creationDate
                request.location = location
                request.isFavorite = favorite
                if let placeholder = request.placeholderForCreatedAsset {
                    placeholderID.withLock { $0 = placeholder.localIdentifier }
                    for album in albumsToAdd {
                        PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                    }
                }
            }
        } catch {
            throw ReelMementoError.photosImportFailed((error as NSError).localizedDescription)
        }
        guard let id = placeholderID.withLock({ $0 }) else {
            throw ReelMementoError.photosImportFailed("no placeholder identifier")
        }
        return id
    }

    /// Output filename: original base name + suffix, so the copy is distinguishable from the
    /// original when exported (Photos keeps both).
    static func outputFilename(original: String?, profile: CompressionProfile) -> String {
        let base = ((original ?? "Video") as NSString).deletingPathExtension
        let suffix: String = switch profile.resolution {
        case .original: "RM"
        case .p2160: "RM2160p"
        case .p1440: "RM1440p"
        case .p1080: "RM1080p"
        case .p720: "RM720p"
        case .p540: "RM540p"
        }
        return "\(base)_\(suffix).MOV"
    }

    /// True for names this app gives its outputs (`…_RM1080p.MOV`). Name-based only: it cannot
    /// prove where a file came from.
    static func isOutputFilename(_ name: String) -> Bool { sourceBaseName(ofOutput: name) != nil }

    /// The original's base name for an output name (`IMG_0001_RM1080p.MOV` → `IMG_0001`), or nil
    /// when the name is not one this app gives its outputs.
    static func sourceBaseName(ofOutput name: String) -> String? {
        let lower = name.lowercased()
        for preset in ResolutionPreset.allCases {
            var profile = CompressionProfile.default
            profile.resolution = preset
            let suffix = outputFilename(original: "", profile: profile)
            if lower.hasSuffix(suffix.lowercased()) { return String(name.dropLast(suffix.count)) }
        }
        return nil
    }

    /// Possible duplicates after an interrupted save: same capture date and close duration,
    /// excluding the source itself. Used to warn the user, never to auto-adopt or delete.
    func duplicateCandidates(sourceAssetID: String, expectedDuration: Double) -> Int {
        guard let source = PHAsset.fetchAssets(withLocalIdentifiers: [sourceAssetID], options: nil).firstObject,
              let date = source.creationDate else { return 0 }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d AND creationDate == %@", PHAssetMediaType.video.rawValue, date as NSDate)
        var count = 0
        PHAsset.fetchAssets(with: options).enumerateObjects { a, _, _ in
            if a.localIdentifier != sourceAssetID, abs(a.duration - expectedDuration) < 0.5 { count += 1 }
        }
        return count
    }
}
