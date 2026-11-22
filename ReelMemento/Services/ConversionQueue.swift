import Foundation
import Observation
import os

/// Serial job queue (one active transcode at a time to limit memory and heat).
/// Owns job state and persistence; all media work happens in the injected pipeline.
@MainActor
@Observable
final class ConversionQueue {
    private(set) var jobs: [ConversionJob] = []
    private(set) var activeJobID: UUID?
    private(set) var isWaitingForThermal = false
    /// Restored jobs that would write a new copy to Photos wait for an explicit Resume. Not persisted:
    /// every launch asks again.
    private var heldJobIDs: Set<UUID> = []

    @ObservationIgnored private let pipeline: any ConversionPipelineProtocol
    @ObservationIgnored private let store: any JobStoring
    @ObservationIgnored private let duplicateCandidates: @Sendable (String, Double) -> Int
    @ObservationIgnored private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    @ObservationIgnored private let lifecycle: QueueLifecycle
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var current: Task<PipelineOutcome, Error>?
    @ObservationIgnored private var requeueOnCancel = false
    /// Jobs counted in the progress reported while the queue runs (reset each time it starts).
    @ObservationIgnored private var batch: [UUID] = []
    @ObservationIgnored private let log = Logger(subsystem: "com.reelmemento.app", category: "queue")

    init(pipeline: any ConversionPipelineProtocol,
         store: any JobStoring,
         duplicateCandidates: @escaping @Sendable (String, Double) -> Int = { _, _ in 0 },
         thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         lifecycle: QueueLifecycle = .none) {
        self.pipeline = pipeline
        self.store = store
        self.duplicateCandidates = duplicateCandidates
        self.thermalState = thermalState
        self.lifecycle = lifecycle
    }

    // MARK: - Public API

    /// Loads persisted jobs and reconciles anything interrupted by a crash or termination.
    func restore() async {
        jobs = await store.load()
        for i in jobs.indices where jobs[i].state.isActive {
            if jobs[i].outputAssetID != nil {
                // Photos write finished: resume at Level-2 verification (no re-import).
                jobs[i].state = .queued
                jobs[i].stageProgress = 0
            } else if jobs[i].savingStartedAt != nil {
                // Interrupted during the Photos write: we cannot know whether the asset exists.
                let n = duplicateCandidates(jobs[i].sourceAssetID, jobs[i].report?.source.durationSeconds ?? 0)
                jobs[i].state = .failed
                jobs[i].error = JobError(ReelMementoError.possibleDuplicateImport(candidates: n))
                FileManager.default.removeWorkDirectory(for: jobs[i].id)
            } else {
                // Nothing irreversible happened: restart from the beginning.
                resetForRestart(&jobs[i])
            }
            jobs[i].updatedAt = Date()
        }
        // Re-verifying an already saved copy only reads Photos, so it may continue on its own.
        heldJobIDs = Set(jobs.filter { $0.state == .queued && $0.outputAssetID == nil }.map(\.id))
        await persist()
        startIfNeeded()
    }

    /// Restored jobs still waiting for the user.
    var heldCount: Int { jobs.filter { $0.state == .queued && heldJobIDs.contains($0.id) }.count }

    func resumeHeld() {
        heldJobIDs.removeAll()
        startIfNeeded()
    }

    /// A video already waiting or in progress with the same settings is not added again: it would only
    /// add a second identical copy to Photos. Asking again releases such a job if it was held.
    func enqueue(assetIDs: [String], filenames: [String: String] = [:], profile: CompressionProfile) {
        for id in assetIDs {
            if let pending = pendingJob(assetID: id, profile: profile) {
                heldJobIDs.remove(pending.id)
            } else {
                jobs.append(ConversionJob(sourceAssetID: id, sourceFilename: filenames[id], profile: profile))
            }
        }
        Task { await persist() }
        startIfNeeded()
    }

    func cancel(_ jobID: UUID) {
        guard let i = index(jobID), jobs[i].state.isCancellable else { return }
        if jobID == activeJobID {
            current?.cancel()               // pipeline throws CancellationError → handled in run()
        } else {
            jobs[i].state = .cancelled
            jobs[i].error = JobError(ReelMementoError.cancelled)
            jobs[i].updatedAt = Date()
            Task { await persist() }
        }
    }

    /// `true` when retrying needs explicit user confirmation (possible duplicate import).
    func retryNeedsConfirmation(_ jobID: UUID) -> Bool {
        guard let i = index(jobID) else { return false }
        return jobs[i].error?.code == ReelMementoError.possibleDuplicateImport(candidates: 0).code
    }

    func retry(_ jobID: UUID) {
        guard let i = index(jobID), jobs[i].state.canRetry else { return }
        heldJobIDs.remove(jobID)             // retrying is an explicit request
        if jobs[i].outputAssetID != nil {
            jobs[i].state = .queued          // only re-verify the already imported asset
            jobs[i].error = nil
        } else {
            resetForRestart(&jobs[i])
        }
        jobs[i].updatedAt = Date()
        Task { await persist() }
        startIfNeeded()
    }

    func remove(_ jobID: UUID) {
        guard let i = index(jobID), jobs[i].state.isTerminal else { return }
        jobs.remove(at: i)
        Task { await persist() }
    }

    func clearFinished() {
        jobs.removeAll { $0.state.isTerminal }
        Task { await persist() }
    }

    func job(_ id: UUID) -> ConversionJob? { index(id).map { jobs[$0] } }

    func hasPendingJob(assetID: String, profile: CompressionProfile) -> Bool {
        pendingJob(assetID: assetID, profile: profile) != nil
    }

    private func pendingJob(assetID: String, profile: CompressionProfile) -> ConversionJob? {
        jobs.first { $0.sourceAssetID == assetID && $0.profile == profile && !$0.state.isTerminal }
    }

    /// The video already has a compressed copy made by this app (as far as the job history knows).
    func hasCompletedJob(assetID: String) -> Bool {
        jobs.contains { $0.sourceAssetID == assetID && ($0.state == .completedVerified || $0.state == .completedWithWarnings) }
    }

    var isRunning: Bool { runner != nil }

    /// Called when the system is about to suspend the app (background time expiring, or the user
    /// stopped it from the system progress UI). A cancellable active job is stopped and put back in the
    /// queue instead of failing, and all waiting jobs are held until the user resumes them.
    func handleBackgroundExpiration() {
        heldJobIDs.formUnion(jobs.filter { $0.state == .queued }.map(\.id))
        guard let id = activeJobID, let i = index(id), jobs[i].state.isCancellable else { return }
        heldJobIDs.insert(id)
        requeueOnCancel = true
        current?.cancel()
    }

    // MARK: - Processing

    private func startIfNeeded() {
        guard runner == nil, nextRunnable() != nil else { return }
        batch = []
        runner = Task { [weak self] in
            await self?.drain()
        }
        reportProgress()   // before starting, so the background task opens with a current subtitle
        lifecycle.processingStarted()
    }

    private func nextRunnable() -> ConversionJob? {
        jobs.first { $0.state == .queued && !heldJobIDs.contains($0.id) }
    }

    private func drain() async {
        while let next = nextRunnable() {
            await waitForAcceptableThermalState()
            await run(next.id)
        }
        runner = nil
        lifecycle.processingStopped()
    }

    private func waitForAcceptableThermalState() async {
        while thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            isWaitingForThermal = true
            try? await Task.sleep(for: .seconds(10))
        }
        isWaitingForThermal = false
    }

    private func run(_ jobID: UUID) async {
        guard let job = job(jobID) else { return }
        activeJobID = jobID
        // The requeue request belongs to this run only, however it ended (completed, wrapped error…);
        // a leftover flag would turn a later user cancel into a restart.
        defer { activeJobID = nil; current = nil; requeueOnCancel = false }

        let pipeline = self.pipeline
        let emit: @Sendable (ConversionState?, PipelineCheckpoint?) async -> Void = { [weak self] state, checkpoint in
            await self?.apply(jobID: jobID, state: state, checkpoint: checkpoint)
        }
        let progress: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.updateProgress(jobID: jobID, value) }
        }
        let task = Task.detached(priority: .userInitiated) {
            try await pipeline.run(job: job, emit: emit, progress: progress)
        }
        current = task

        do {
            let outcome = try await task.value
            finish(jobID, state: outcome.state, error: outcome.error, report: outcome.report)
        } catch is CancellationError {
            if requeueOnCancel {
                if let i = index(jobID) { resetForRestart(&jobs[i]) }
            } else {
                finish(jobID, state: .cancelled, error: JobError(ReelMementoError.cancelled), report: nil)
            }
        } catch let error as ReelMementoError {
            switch error {
            case .unsupportedFormat(let reason):
                finish(jobID, state: .unsupported, error: JobError(error), report: nil, unsupportedReason: reason)
            case .editedAssetUnsupported:
                finish(jobID, state: .unsupported, error: JobError(error), report: nil, unsupportedReason: error.userMessage)
            default:
                finish(jobID, state: .failed, error: JobError(error), report: nil)
            }
        } catch {
            finish(jobID, state: .failed, error: JobError(error), report: nil)
        }
        await persist()
    }

    private func apply(jobID: UUID, state: ConversionState?, checkpoint: PipelineCheckpoint?) async {
        guard let i = index(jobID) else { return }
        if let state {
            if jobs[i].state.canTransition(to: state) {
                jobs[i].state = state
                jobs[i].stageProgress = 0
            } else {
                log.error("Ignored illegal transition \(self.jobs[i].state.rawValue, privacy: .public) → \(state.rawValue, privacy: .public)")
            }
        }
        switch checkpoint {
        case .sourceFilename(let name)?: jobs[i].sourceFilename = name
        case .report(let r)?: jobs[i].report = r
        case .transcoded(let e, let d)?: jobs[i].expectation = e; jobs[i].writeDecisions = d
        case .savingStarted(let date)?: jobs[i].savingStartedAt = date
        case .outputAsset(let id)?: jobs[i].outputAssetID = id
        case nil: break
        }
        jobs[i].updatedAt = Date()
        reportProgress()
        await persist()   // checkpoints must hit disk before the pipeline continues
    }

    private func updateProgress(jobID: UUID, _ value: Double) {
        guard let i = index(jobID), !jobs[i].state.isTerminal else { return }
        jobs[i].stageProgress = value
        reportProgress()
    }

    /// Overall progress of the current run, including jobs added while it runs.
    private func reportProgress() {
        guard runner != nil else { return }
        for job in jobs where !job.state.isTerminal && !heldJobIDs.contains(job.id) && !batch.contains(job.id) {
            batch.append(job.id)
        }
        guard !batch.isEmpty else { return }
        let fractions = batch.map { id in job(id).map(Self.fraction(of:)) ?? 1 }   // removed jobs are finished
        lifecycle.progressChanged(fractions.reduce(0, +) / Double(batch.count),
                                  fractions.filter { $0 >= 1 }.count, batch.count)
    }

    /// Rough share of a job's work: the iCloud download and the transcode take most of the time.
    private static func fraction(of job: ConversionJob) -> Double {
        if job.state.isTerminal { return 1 }
        let stage: (start: Double, span: Double)
        switch job.state {
        case .fetchingOriginal: stage = (0, 0.3)
        case .readingMetadata: stage = (0.3, 0.02)
        case .transcoding: stage = (0.32, 0.5)
        case .writingMetadata: stage = (0.82, 0.03)
        case .verifyingFile: stage = (0.85, 0.05)
        case .savingToPhotos: stage = (0.9, 0.05)
        case .verifyingPhotosAsset: stage = (0.95, 0.05)
        default: return 0
        }
        return stage.start + stage.span * min(max(job.stageProgress, 0), 1)
    }

    private func finish(_ jobID: UUID, state: ConversionState, error: JobError?, report: MetadataVerificationReport?,
                        unsupportedReason: String? = nil) {
        guard let i = index(jobID) else { return }
        jobs[i].state = state
        jobs[i].error = error
        jobs[i].unsupportedReason = unsupportedReason
        if let report { jobs[i].report = report }
        jobs[i].stageProgress = state.isTerminal ? 1 : 0
        jobs[i].updatedAt = Date()
        reportProgress()
        if state == .completedVerified || state == .completedWithWarnings { lifecycle.jobCompleted(jobs[i]) }
        // Terminal: working files are no longer needed for recovery (re-verification uses Photos).
        FileManager.default.removeWorkDirectory(for: jobID)
    }

    private func resetForRestart(_ job: inout ConversionJob) {
        FileManager.default.removeWorkDirectory(for: job.id)
        job.state = .queued
        job.stageProgress = 0
        job.error = nil
        job.unsupportedReason = nil
        job.report = nil
        job.savingStartedAt = nil
        job.expectation = nil
        job.writeDecisions = nil
    }

    private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }

    private func persist() async { await store.save(jobs) }
}

/// Hooks for app-level side effects while the queue is busy (idle timer, background time).
@MainActor
struct QueueLifecycle {
    var processingStarted: () -> Void
    var processingStopped: () -> Void
    /// Overall progress 0…1 of the current run, finished job count, total job count.
    var progressChanged: (Double, Int, Int) -> Void = { _, _, _ in }
    /// A job finished with a verified copy in Photos.
    var jobCompleted: (ConversionJob) -> Void = { _ in }
    static let none = QueueLifecycle(processingStarted: {}, processingStopped: {})
}
