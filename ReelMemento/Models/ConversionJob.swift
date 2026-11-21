import Foundation

struct ConversionJob: Codable, Identifiable, Sendable {
    let id: UUID
    let sourceAssetID: String
    var sourceFilename: String?
    var profile: CompressionProfile
    var state: ConversionState
    /// 0…1 progress of the current stage (download or encode).
    var stageProgress: Double
    var createdAt: Date
    var updatedAt: Date
    var error: JobError?
    var unsupportedReason: String?
    /// Built up stage by stage; contains real values only.
    var report: MetadataVerificationReport?

    // Crash-recovery checkpoints (persisted before/after the irreversible Photos write).
    var savingStartedAt: Date?
    var outputAssetID: String?
    var expectation: MetadataValidator.Expectation?
    var writeDecisions: [MetadataWriteDecision]?

    init(sourceAssetID: String, sourceFilename: String?, profile: CompressionProfile, now: Date = Date()) {
        self.id = UUID()
        self.sourceAssetID = sourceAssetID
        self.sourceFilename = sourceFilename
        self.profile = profile
        self.state = .queued
        self.stageProgress = 0
        self.createdAt = now
        self.updatedAt = now
    }
}
