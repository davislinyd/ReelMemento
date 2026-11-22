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
    /// Assets whose cancellation surfaces as another error (like MetadataReader failures, which the
    /// real pipeline reports as `corruptSource`).
    var wrapsCancellation: Set<String> = []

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
            do {
                while true { try await Task.sleep(for: .milliseconds(20)) }
            } catch {
                if wrapsCancellation.contains(job.sourceAssetID) { throw ReelMementoError.corruptSource("cancelled") }
                throw error
            }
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

    func testSameVideoAndSettingsIsNotQueuedTwice() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .hangUntilCancelled), store: MemoryStore())
        queue.enqueue(assetIDs: ["A"], profile: .default)
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        XCTAssertEqual(queue.jobs.map(\.sourceAssetID), ["A", "B"], "a pending duplicate would only add a second copy")
        XCTAssertTrue(queue.hasPendingJob(assetID: "A", profile: .default))
        var other = CompressionProfile.default
        other.resolution = .p720
        XCTAssertFalse(queue.hasPendingJob(assetID: "A", profile: other))
        queue.enqueue(assetIDs: ["A"], profile: other)
        XCTAssertEqual(queue.jobs.count, 3, "different settings are a different request")
        for job in queue.jobs { queue.cancel(job.id) }
        await waitUntil(queue) { queue.jobs.allSatisfy { $0.state.isTerminal } }
        // Once finished, the same request may be queued again (e.g. after deleting the copy).
        queue.enqueue(assetIDs: ["A"], profile: .default)
        XCTAssertEqual(queue.jobs.count, 4)
        queue.cancel(queue.jobs[3].id)
        await waitUntil(queue) { queue.jobs[3].state.isTerminal }
    }

    func testBackgroundExpirationDoesNotTurnALaterCancelIntoARestart() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .hangUntilCancelled, wrapsCancellation: ["A"]),
                                    store: MemoryStore())
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        await waitUntil(queue) { queue.jobs[0].state == .transcoding }
        queue.handleBackgroundExpiration()
        await waitUntil(queue) { queue.jobs[0].state == .failed }
        await waitUntil(queue) { !queue.isRunning }
        queue.resumeHeld()
        await waitUntil(queue) { queue.jobs[1].state == .transcoding }
        queue.cancel(queue.jobs[1].id)
        await waitUntil(queue) { queue.jobs[1].state.isTerminal }
        XCTAssertEqual(queue.jobs[1].state, .cancelled, "a user cancel must never restart the job")
    }

    func testBackgroundExpirationRequeuesActiveJobAndHoldsTheRest() async {
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .hangUntilCancelled), store: MemoryStore())
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        await waitUntil(queue) { queue.jobs[0].state == .transcoding }
        queue.handleBackgroundExpiration()
        await waitUntil(queue) { !queue.isRunning }
        XCTAssertFalse(queue.isRunning, "nothing may restart while iOS suspends the app")
        XCTAssertEqual(queue.jobs.map(\.state), [.queued, .queued])
        XCTAssertEqual(queue.heldCount, 2)
        queue.resumeHeld()
        await waitUntil(queue) { queue.jobs[0].state == .transcoding }
        XCTAssertEqual(queue.heldCount, 0)
        queue.cancel(queue.jobs[0].id)
        queue.cancel(queue.jobs[1].id)
        await waitUntil(queue) { queue.jobs.allSatisfy { $0.state.isTerminal } }
    }

    func testProgressCoversTheWholeRun() async {
        var reported: [(Double, Int, Int)] = []
        var stopped = false
        let lifecycle = QueueLifecycle(processingStarted: {}, processingStopped: { stopped = true },
                                       progressChanged: { reported.append(($0, $1, $2)) })
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore(), lifecycle: lifecycle)
        queue.enqueue(assetIDs: ["A", "B"], profile: .default)
        await waitUntil(queue) { stopped }
        XCTAssertTrue(stopped)
        let fractions = reported.map(\.0)
        XCTAssertEqual(fractions, fractions.sorted(), "progress must never go backwards")
        XCTAssertEqual(reported.first?.0, 0)
        XCTAssertEqual(reported.last?.0, 1)
        XCTAssertEqual(reported.last?.1, 2)
        XCTAssertTrue(reported.allSatisfy { $0.2 == 2 })
    }

    func testOnlyVerifiedJobsReportCompletion() async {
        var completed: [String] = []
        var lifecycle = QueueLifecycle.none
        lifecycle.jobCompleted = { completed.append($0.sourceAssetID + ":" + ($0.outputAssetID ?? "-")) }
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore(), lifecycle: lifecycle)
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(completed, ["A:NEW-ASSET"])

        completed = []
        let failing = ConversionQueue(pipeline: FakePipeline(mode: .fail), store: MemoryStore(), lifecycle: lifecycle)
        failing.enqueue(assetIDs: ["B"], profile: .default)
        await waitUntil(failing) { failing.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(failing.jobs.first?.state, .failed)
        XCTAssertTrue(completed.isEmpty)
    }

    func testRecoveryRestartsJobInterruptedBeforeSave() async {
        var job = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        job.state = .transcoding
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore([job]))
        await queue.restore()
        // Restarting writes a new copy to Photos: it waits until the user resumes it.
        await waitUntil(queue, timeout: 0.3) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(queue.jobs[0].state, .queued)
        XCTAssertFalse(queue.isRunning)
        XCTAssertEqual(queue.heldCount, 1)
        queue.resumeHeld()
        await waitUntil(queue) { queue.jobs.first?.state.isTerminal == true }
        XCTAssertEqual(queue.jobs[0].state, .completedVerified)
        XCTAssertEqual(queue.heldCount, 0)
    }

    func testRequestingAWaitingJobAgainReleasesIt() async {
        let old = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore([old]))
        await queue.restore()
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue) { queue.jobs[0].state.isTerminal }
        XCTAssertEqual(queue.jobs.count, 1, "no second copy")
        XCTAssertEqual(queue.jobs[0].state, .completedVerified)
    }

    func testNewJobsRunWhileRestoredJobsWait() async {
        let old = ConversionJob(sourceAssetID: "A", sourceFilename: nil, profile: .default)
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore([old]))
        await queue.restore()
        queue.enqueue(assetIDs: ["B"], profile: .default)
        await waitUntil(queue) { queue.jobs[1].state.isTerminal }
        XCTAssertEqual(queue.jobs[1].state, .completedVerified)
        XCTAssertEqual(queue.jobs[0].state, .queued, "the restored job still waits for Resume")
        queue.cancel(queue.jobs[0].id)
        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(queue.heldCount, 0)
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
                                    thermal: ThermalGate(state: { hot.value ? .serious : .nominal }, interval: 0.01))
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue, timeout: 0.5) { queue.isWaitingForThermal }
        XCTAssertTrue(queue.isWaitingForThermal)
        XCTAssertEqual(queue.jobs[0].state, .queued)
        hot.value = false   // let the waiting loop finish so no task outlives the test
    }

    func testThermalPauseResumesOnlyWhenNominal() async {
        let state = OSAllocatedUnfairLockBox<ProcessInfo.ThermalState>(.serious)
        let queue = ConversionQueue(pipeline: FakePipeline(mode: .success), store: MemoryStore(),
                                    thermal: ThermalGate(state: { state.value }, interval: 0.01))
        queue.enqueue(assetIDs: ["A"], profile: .default)
        await waitUntil(queue, timeout: 0.5) { queue.isWaitingForThermal }
        state.value = .fair
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(queue.isWaitingForThermal, "fair is not cool enough to resume")
        XCTAssertEqual(queue.jobs[0].state, .queued)
        state.value = .nominal
        await waitUntil(queue) { queue.jobs[0].state.isTerminal }
        XCTAssertEqual(queue.jobs[0].state, .completedVerified)
        XCTAssertFalse(queue.isWaitingForThermal)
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
