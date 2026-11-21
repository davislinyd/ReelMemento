import Foundation

/// User-facing error model. `errorDescription` is plain language; `technicalDetail` goes only into
/// diagnostic reports and must never contain GPS coordinates or other sensitive metadata.
enum ReelMementoError: Error, Sendable, Equatable {
    case photosAccessDenied
    case photosAccessRestricted
    case sourceMissing
    case iCloudDownloadFailed(String)
    case networkUnavailable
    case editedAssetUnsupported
    case unsupportedFormat(String)
    case corruptSource(String)
    case insufficientStorage(required: Int64, available: Int64)
    case codecUnavailable(OutputCodec)
    case exportFailed(String)
    case cancelled
    case interrupted
    case metadataWriteFailed(String)
    case fileVerificationFailed
    case outputNotSmaller(original: Int64, output: Int64)
    case photosImportFailed(String)
    case photosVerificationFailed(String)
    case possibleDuplicateImport(candidates: Int)
    case notAllowedInFixtureMode

    var code: String {
        switch self {
        case .photosAccessDenied: "photosAccessDenied"
        case .photosAccessRestricted: "photosAccessRestricted"
        case .sourceMissing: "sourceMissing"
        case .iCloudDownloadFailed: "iCloudDownloadFailed"
        case .networkUnavailable: "networkUnavailable"
        case .editedAssetUnsupported: "editedAssetUnsupported"
        case .unsupportedFormat: "unsupportedFormat"
        case .corruptSource: "corruptSource"
        case .insufficientStorage: "insufficientStorage"
        case .codecUnavailable: "codecUnavailable"
        case .exportFailed: "exportFailed"
        case .cancelled: "cancelled"
        case .interrupted: "interrupted"
        case .metadataWriteFailed: "metadataWriteFailed"
        case .fileVerificationFailed: "fileVerificationFailed"
        case .outputNotSmaller: "outputNotSmaller"
        case .photosImportFailed: "photosImportFailed"
        case .photosVerificationFailed: "photosVerificationFailed"
        case .possibleDuplicateImport: "possibleDuplicateImport"
        case .notAllowedInFixtureMode: "notAllowedInFixtureMode"
        }
    }

    var userMessage: String {
        switch self {
        case .photosAccessDenied:
            String(localized: "ReelMemento doesn't have access to your Photos library. You can allow access in Settings.")
        case .photosAccessRestricted:
            String(localized: "Photos access is restricted on this device (for example by Screen Time or a device profile).")
        case .sourceMissing:
            String(localized: "The original video is no longer available in your library.")
        case .iCloudDownloadFailed:
            String(localized: "The original video couldn't be downloaded from iCloud Photos. Check your connection and try again.")
        case .networkUnavailable:
            String(localized: "This video is stored in iCloud and no network connection is available.")
        case .editedAssetUnsupported:
            String(localized: "This video has been edited in Photos. Edited videos aren't supported yet, so it was skipped.")
        case .unsupportedFormat(let reason):
            String(localized: "This video format isn't supported yet: \(reason)")
        case .corruptSource:
            String(localized: "The original video couldn't be read. It may be damaged.")
        case .insufficientStorage(let required, let available):
            String(localized: "Not enough free storage. About \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) is needed, but only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) is available. Free up space and try again.")
        case .codecUnavailable(let codec):
            String(localized: "\(codec.displayName) encoding isn't available on this device. Choose another codec.")
        case .exportFailed:
            String(localized: "Compression failed. Your original video was not changed.")
        case .cancelled:
            String(localized: "Cancelled. Your original video was not changed.")
        case .interrupted:
            String(localized: "The app was interrupted while processing. The job can be retried safely.")
        case .metadataWriteFailed:
            String(localized: "Metadata couldn't be written to the compressed video.")
        case .fileVerificationFailed:
            String(localized: "The compressed file didn't pass verification, so it was not saved to Photos. Your original video was not changed.")
        case .outputNotSmaller(let original, let output):
            String(localized: "The compressed file (\(ByteCountFormatter.string(fromByteCount: output, countStyle: .file))) isn't smaller than the original (\(ByteCountFormatter.string(fromByteCount: original, countStyle: .file))), so it was not saved to Photos. Your original video was not changed.")
        case .photosImportFailed:
            String(localized: "The compressed video couldn't be saved to Photos. Your original video was not changed.")
        case .photosVerificationFailed:
            String(localized: "The video was saved, but the copy in Photos couldn't be verified.")
        case .possibleDuplicateImport(let n):
            String(localized: "The app stopped while saving to Photos. \(n) possible copies were found — check your library before retrying to avoid duplicates.")
        case .notAllowedInFixtureMode:
            String(localized: "Test mode only processes the synthetic test videos.")
        }
    }

    var technicalDetail: String? {
        switch self {
        case .iCloudDownloadFailed(let s), .unsupportedFormat(let s), .corruptSource(let s), .exportFailed(let s),
             .metadataWriteFailed(let s), .photosImportFailed(let s), .photosVerificationFailed(let s):
            s
        default:
            nil
        }
    }
}

extension ReelMementoError: LocalizedError {
    var errorDescription: String? { userMessage }
}

/// Persistable form of an error attached to a job.
struct JobError: Codable, Hashable, Sendable {
    var code: String
    var message: String
    var technicalDetail: String?

    init(_ error: Error) {
        if let e = error as? ReelMementoError {
            code = e.code; message = e.userMessage; technicalDetail = e.technicalDetail
        } else if error is CancellationError {
            let e = ReelMementoError.cancelled
            code = e.code; message = e.userMessage; technicalDetail = nil
        } else {
            let ns = error as NSError
            code = "unexpected"
            message = String(localized: "An unexpected error occurred. Your original video was not changed.")
            technicalDetail = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        }
    }
}

extension OutputCodec {
    var displayName: String {
        switch self {
        case .hevc: "HEVC (H.265)"
        case .h264: "H.264"
        }
    }
}
