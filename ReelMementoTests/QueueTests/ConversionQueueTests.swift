import XCTest
@testable import ReelMemento

/// In-memory store so queue tests never touch the app's real job file.
actor MemoryStore: JobStoring {
    var jobs: [ConversionJob]
    init(_ jobs: [ConversionJob] = []) { self.jobs = jobs }
    func load() -> [ConversionJob] { jobs }
    func save(_ jobs: [ConversionJob]) { self.jobs = jobs }
}

/// Scripted pipeline: emits the normal state sequence, then returns or throws as configured.
struct FakePipeline: ConversionPipelineProtocol {
    enum Mode: Sendable { case success, unsupported, fail, hangUntilCancelled, verifyOnly }
    var mode: Mode

    func run(job: ConversionJob,
             emit: @escaping @Sendable (ConversionState?, PipelineCheckpoint?) async -> Void,
             progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome {
        let report = MetadataVerificationReport(
            jobID: job.id, createdAt: Date(), profile: job.profile,
            source: MetadataSnapshot(capturedAt: Date(), sourceAssetIdentifier: job.sourceAssetID, filename: nil, containerType: nil,
                                     fileSize: 100, captureDate: nil, captureDateRaw: nil, captureUTCOffsetSeconds: nil,
                                     location: nil, locationRaw: nil, make: nil, model: nil, software: nil, durationSeconds: 1,
                                     video: nil, videoTrackCount: 1, audioTracks: [], timedMetadataTrackCount: 0, otherTrackCount: 0,
                                     metadataItems: [], photos: nil),
            output: nil, results: [], writeDecisions: [], outcome: .passed, originalFileSize: 100, outputFileSize: 40)
        if mode == .verifyOnly {
            XCTAssertNotNil(job.outputAssetID, "recovery must resume at verification")
            await emit(.verifyingPhotosAsset, nil)
            return PipelineOutcome(state: .completedVerified, report: report, error: nil)
        }
        await emit(.fetchingOriginal, nil)
        switch mode {
        case .unsupported: throw ReelMementoError.unsupportedFormat("HDR")
        case .fail: throw ReelMementoError.exportFailed("boom")
        case .hangUntilCancelled:
            await emit(.readingMetadata, nil)
            await emit(.transcoding, nil)
            while true { try await Task.sleep(for: .milliseconds(20)) }
        default: break
        }
        for s in [ConversionState.readingMetadata, .transcoding, .writingMetadata, .verifyingFile, .savingToPhotos] {
            await emit(s, nil)
        }
        await emit(nil, .savingStarted(Date()))
        await emit(nil, .outputAsset("NEW-ASSET"))
        await emit(.verifyingPhotosAsset, nil)
        return PipelineOutcome(state: .completedVerified, report: report, error: nil)
    }
}

@MainActor
final class ConversionQueueTests: XCTestCase {

    private func waitUntil(_ queue: ConversionQueue, timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testSuccessfulJobRecordsCheckpointsAndPersists() async {
        let store = MemoryStore()
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: store)
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        let job = queue.jobs[0]
        XCTAssertEqual(job.state, .completedVerified)
        XCTAssertEqual(job.outputAssetID, "NEW-ASSET")
        XCTAssertNotNil(job.savingStartedAt)
        await waitUntil(queue) { true }
        let persisted = await store.jobs
        XCTAssertEqual(persisted.first?.state, .completedVerified)
    }

    func testUnsupportedIsNotFailure() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .unsupported), store: MemoryStore())
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(queue.jobs[0].state, .unsupported)
        XCTAssertEqual(queue.jobs[0].unsupportedReason, "HDR")
    }

    func testFailedJobCanBeRetried() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .fail), store: MemoryStore())
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state == .failed }
        XCTAssertEqual(queue.jobs[0].error?.code, "exportFailed")
        XCTAssertTrue(queue.jobs[0].state.canRetry)
        queue.retry(queue.jobs[0].id)
        XCTAssertNil(queue.jobs[0].error)
        await waitUntil(queue) { queue.jobs.first?.state == .failed }
        XCTAssertEqual(queue.jobs[0].state, .failed, "never marked successful")
    }

    func testCancellationOfActiveJob() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .hangUntilCancelled), store: MemoryStore())
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state == .transcoding }
        queue.cancel(queue.jobs[0].id)
        await waitUntil(queue) { queue.jobs.first?.state == .cancelled }
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        // Second job proceeds after the first is cancelled (serial queue).
        await waitUntil(queue) { queue.jobs[1].state == .transcoding }
        XCTAssertEqual(queue.jobs[1].state, .transcoding)
        queue.cancel(queue.jobs[1].id)
        await waitUntil(queue) { queue.jobs[1].state == .cancelled }
    }

    func testQueuedJobCancelledWithoutRunning() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .hangUntilCancelled), store: MemoryStore())
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state == .transcoding }
        queue.cancel(queue.jobs[1].id)
        XCTAssertEqual(queue.jobs[1].state, .cancelled)
        queue.cancel(queue.jobs[0].id)
        await waitUntil(queue) { queue.jobs[0].state == .cancelled }
    }

    func testRecoveryRestartsJobInterruptedBeforeSave() async {
        var job = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        job.state = .transcoding
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore([job]))
        await queue.restore()
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(queue.jobs[0].state, .completedVerified)
    }

    func testRecoveryAfterSaveOnlyReverifies() async {
        var job = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        job.state = .verifyingPhotosAsset
        job.savingStartedAt = Date()
        job.outputAssetID = "NEW"
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .verifyOnly), store: MemoryStore([job]))
        await queue.restore()
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(queue.jobs[0].state, .completedVerified)
        XCTAssertEqual(queue.jobs[0].outputAssetID, "NEW")
    }

    func testInterruptedDuringSaveIsFlaggedAsPossibleDuplicate() async {
        var job = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        job.state = .savingToPhotos
        job.savingStartedAt = Date()
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore([job]),
                                    duplicateCandidates: { _, _ in 1 })
        await queue.restore()
        XCTAssertEqual(queue.jobs[0].state, .failed)
        XCTAssertEqual(queue.jobs[0].error?.code, "possibleDuplicateImport")
        XCTAssertTrue(queue.retryNeedsConfirmation(queue.jobs[0].id), "no automatic re-import")
    }

    func testThermalPauseDelaysStart() async {
        let hot = OSAllocatedUnfairLockBox<Bool>(true)
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore(),
                                    thermalState: { hot.value ? .serious : .nominal })
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue, timeout: 0.5) { queue.isWaitingForThermal }
        XCTAssertTrue(queue.isWaitingForThermal)
        XCTAssertEqual(queue.jobs[0].state, .queued)
        hot.value = false   // let the waiting loop finish so no task outlives the test
    }

    func testStateMachineRejectsSkippingAhead() {
        XCTAssertTrue(ConversionState.queued.canTransition(to: .fetchingOriginal))
        XCTAssertFalse(ConversionState.queued.canTransition(to: .savingToPhotos))
        XCTAssertFalse(ConversionState.transcoding.canTransition(to: .completedVerified))
        XCTAssertTrue(ConversionState.verifyingPhotosAsset.canTransition(to: .completedVerified))
        XCTAssertFalse(ConversionState.completedVerified.canTransition(to: .failed))
        XCTAssertFalse(ConversionState.savingToPhotos.isCancellable)
    }
}
