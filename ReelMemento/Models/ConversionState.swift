import Foundation

/// Job state machine (prompt §7). Terminal states never transition again except through an
/// explicit user retry, which resets the job to `queued`.
enum ConversionState: String, Codable, CaseIterable, Sendable {
    case queued
    case fetchingOriginal
    case readingMetadata
    case transcoding
    case writingMetadata
    case verifyingFile
    case savingToPhotos
    case verifyingPhotosAsset
    case completedVerified
    case completedWithWarnings
    case failed
    case cancelled
    case unsupported

    var isTerminal: Bool {
        switch self {
        case .completedVerified, .completedWithWarnings, .failed, .cancelled, .unsupported: true
        default: false
        }
    }

    var isActive: Bool { !isTerminal && self != .queued }

    /// Once the Photos write has been requested it cannot be cancelled or rolled back by the app.
    var isCancellable: Bool {
        switch self {
        case .queued, .fetchingOriginal, .readingMetadata, .transcoding, .writingMetadata, .verifyingFile: true
        default: false
        }
    }

    var canRetry: Bool { self == .failed || self == .cancelled }

    /// Legal forward transitions. Used to catch programming errors in the queue.
    func canTransition(to next: ConversionState) -> Bool {
        if next == .failed || next == .cancelled || next == .unsupported { return !isTerminal }
        let order: [ConversionState] = [.queued, .fetchingOriginal, .readingMetadata, .transcoding, .writingMetadata,
                                        .verifyingFile, .savingToPhotos, .verifyingPhotosAsset]
        if next == .completedVerified || next == .completedWithWarnings { return self == .verifyingPhotosAsset }
        if next == .queued { return canRetry || self.isActive }   // retry, or crash recovery reset
        guard let i = order.firstIndex(of: self), let j = order.firstIndex(of: next) else { return false }
        return j == i + 1 || (self == .queued && next == .verifyingPhotosAsset)  // recovery resume
    }
}
