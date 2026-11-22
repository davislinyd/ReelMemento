import Foundation

enum PipelineCheckpoint: Sendable {
    case sourceFilename(String)
    case report(MetadataVerificationReport)
    case transcoded(MetadataValidator.Expectation, [MetadataWriteDecision])
    /// Persisted BEFORE the irreversible Photos write so a crash can be detected.
    case savingStarted(Date)
    case outputAsset(String)
}

struct PipelineOutcome: Sendable {
    var state: ConversionState          // completedVerified / completedWithWarnings / failed
    var report: MetadataVerificationReport
    var error: JobError?
}

protocol ConversionPipelineProtocol: Sendable {
    /// - Parameters:
    ///   - emit: ordered state/checkpoint updates; awaited so they are persisted in order.
    ///   - progress: high-frequency stage progress, fire-and-forget.
    /// - Throws: `ReelMementoError` / `CancellationError` for jobs that end before a verdict.
    func run(job: ConversionJob,
             emit: @escaping @Sendable (ConversionState?, PipelineCheckpoint?) async -> Void,
             progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome
}

/// Runs one job end to end (prompt §6.5 order). Contains no UI and no persistence.
struct ConversionPipeline: ConversionPipelineProtocol {
    var library = PhotoLibraryService()
    var loader = AssetResourceLoader()
    var reader = MetadataReader()
    var transcoder = VideoTranscoder()
    var saver = VideoSaveService()
    var storage = StorageMonitor()
    var playback = PlaybackVerifier()
    var luminance = LuminanceProbe()
    /// DEBUG fixture mode restricts processing to the synthetic test assets.
    var isSourceAllowed: @Sendable (String) -> Bool = { _ in true }

    func run(job: ConversionJob,
             emit: @escaping @Sendable (ConversionState?, PipelineCheckpoint?) async -> Void,
             progress: @escaping @Sendable (Double) -> Void) async throws -> PipelineOutcome {
        guard isSourceAllowed(job.sourceAssetID) else { throw ReelMementoError.notAllowedInFixtureMode }
        let workDir = try FileManager.default.workDirectory(for: job.id)
        let policy = MetadataPreservationPolicy(strictMode: job.profile.strictMode)

        // Recovery: the Photos write already completed before an interruption → only re-verify.
        if let outputID = job.outputAssetID, let report = job.report, let expectation = job.expectation {
            await emit(.verifyingPhotosAsset, nil)
            // Without network: an original offloaded to iCloud again only skips the source comparisons.
            let sourceURL = try? await loader.openOriginal(assetID: job.sourceAssetID, allowNetwork: false) { _ in }.fileURL
            return await verifyPhotosAsset(job: job, outputID: outputID, report: report, expectation: expectation,
                                           decisions: job.writeDecisions ?? [], policy: policy, sourceURL: sourceURL)
        }

        // 1. Fetch original
        await emit(.fetchingOriginal, nil)
        guard let props = library.photosProperties(for: job.sourceAssetID) else { throw ReelMementoError.sourceMissing }
        if let reason = FormatInspector.unsupportedReason(mediaSubtypes: .init(rawValue: props.mediaSubtypesRawValue)) {
            throw ReelMementoError.unsupportedFormat(reason)
        }
        if props.hasAdjustments { throw ReelMementoError.editedAssetUnsupported }
        let roughOutput = StorageMonitor.estimatedOutputBytes(
            duration: props.duration,
            bitrate: VideoTranscoder.targetBitrate(width: 1920, height: 1080, fps: 30, codec: job.profile.codec,
                                                  quality: job.profile.quality, sourceBitrate: 0))
        // The original is read in place; only an iCloud-only one takes space, as an upper-bound estimate
        // (PhotoKit has no public file size).
        let sourceBytes = StorageMonitor.sourceDownloadBytes(
            localSize: await library.localOriginalFileSize(for: job.sourceAssetID),
            estimate: StorageMonitor.estimatedSourceBytes(duration: props.duration, longEdge: max(props.pixelWidth, props.pixelHeight)))
        try storage.ensureSpace(required: StorageMonitor.requiredBytes(sourceDownload: sourceBytes, estimatedOutput: roughOutput),
                                ownWrites: roughOutput)
        let exported = try await loader.openOriginal(assetID: job.sourceAssetID, progress: progress)
        await emit(nil, .sourceFilename(exported.originalFilename))
        try Task.checkCancellation()

        // 2. Read metadata
        await emit(.readingMetadata, nil)
        let source: MetadataSnapshot
        do {
            source = try await reader.read(fileURL: exported.fileURL, sourceAssetIdentifier: job.sourceAssetID, photos: props)
        } catch {
            throw ReelMementoError.corruptSource(error.localizedDescription)
        }
        if let reason = FormatInspector.unsupportedReason(snapshot: source, codec: job.profile.codec) {
            throw ReelMementoError.unsupportedFormat(reason)
        }
        var report = MetadataVerificationReport(
            jobID: job.id, createdAt: Date(), profile: job.profile, source: source, output: nil,
            results: [], writeDecisions: [], outcome: nil,
            originalFileSize: source.fileSize, outputFileSize: nil)
        await emit(nil, .report(report))

        if let v = source.video {
            let natural = CGSize(width: v.naturalWidth, height: v.naturalHeight)
            let target = VideoGeometry.targetNaturalSize(natural: natural, transform: v.transform.cgAffineTransform,
                                                         preset: job.profile.resolution)
            let bitrate = VideoTranscoder.targetBitrate(width: Int(target.width), height: Int(target.height),
                                                        fps: v.nominalFrameRate, codec: job.profile.codec,
                                                        quality: job.profile.quality, sourceBitrate: v.estimatedDataRate, hdr: v.isHLG)
            let estimatedOutput = StorageMonitor.estimatedOutputBytes(duration: source.durationSeconds, bitrate: bitrate)
            try storage.ensureSpace(required: StorageMonitor.requiredBytes(sourceDownload: 0, estimatedOutput: estimatedOutput),
                                    ownWrites: estimatedOutput)
        }
        try Task.checkCancellation()

        // 3–4. Transcode; metadata is embedded when the writer finalizes the movie header.
        await emit(.transcoding, nil)
        let outputURL = workDir.appendingPathComponent("output.mov")
        let result = try await transcoder.transcode(
            source: exported.fileURL, output: outputURL, profile: job.profile,
            onFinalize: { Task { await emit(.writingMetadata, nil) } },
            progress: progress)
        report.writeDecisions = result.writeDecisions
        await emit(nil, .transcoded(result.expectation, result.writeDecisions))

        // 5. Level-1 verification: original file → output file.
        await emit(.verifyingFile, nil)
        let output: MetadataSnapshot
        do { output = try await reader.read(fileURL: outputURL) } catch {
            throw ReelMementoError.exportFailed("output unreadable: \(error.localizedDescription)")
        }
        let rpu = try? await Self.compareRPU(source: exported.fileURL, sourceInfo: source, output: outputURL)
        var rows = MetadataValidator(policy: policy).compareFiles(
            source: source, output: output, expectation: result.expectation, decisions: result.writeDecisions, rpu: rpu)
        rows.append(await playback.verify(fileURL: outputURL, expectation: result.expectation, level: .file, policy: policy))
        rows.append(await luminance.compare(source: exported.fileURL, output: outputURL, level: .file, policy: policy))
        report.output = output
        report.outputFileSize = output.fileSize
        report.results = rows
        report.outcome = policy.evaluate(rows)
        await emit(nil, .report(report))
        if report.outcome == .failed {
            // Never import a file that failed required checks.
            return PipelineOutcome(state: .failed, report: report, error: JobError(ReelMementoError.fileVerificationFailed))
        }
        if let original = report.originalFileSize, let compressed = report.outputFileSize,
           !Self.shouldSave(originalSize: original, outputSize: compressed) {
            // A copy that saves no space only adds a duplicate to the library.
            return PipelineOutcome(state: .failed, report: report,
                                   error: JobError(ReelMementoError.outputNotSmaller(original: original, output: compressed)))
        }
        // The real output size is known now and may exceed the estimate: Photos needs room for its copy.
        if let compressed = report.outputFileSize {
            try storage.ensureSpace(required: compressed + StorageMonitor.safetyMargin, ownWrites: 0)
        }
        // 6. Save to Photos (irreversible; not cancellable from here on).
        await emit(.savingToPhotos, nil)
        // Checked only now: once the queue shows `savingToPhotos` it refuses cancel requests, so one that
        // arrived before is caught here instead of being ignored by the Photos write.
        try Task.checkCancellation()
        await emit(nil, .savingStarted(Date()))
        let filename = VideoSaveService.outputFilename(original: exported.originalFilename, profile: job.profile)
        let newID = try await saver.save(fileURL: outputURL, filename: filename,
                                         sourceAssetID: job.sourceAssetID, profile: job.profile)
        await emit(nil, .outputAsset(newID))
        // Photos holds its own copy now; Level 2 reads that one in place.
        try? FileManager.default.removeItem(at: outputURL)

        // 7–8. Level-2 verification.
        await emit(.verifyingPhotosAsset, nil)
        return await verifyPhotosAsset(job: job, outputID: newID, report: report, expectation: result.expectation,
                                       decisions: result.writeDecisions, policy: policy, sourceURL: exported.fileURL)
    }

    /// Re-fetches the new asset and compares it with the original asset, then re-reads the file
    /// Photos actually stored and compares it with the original file.
    private func verifyPhotosAsset(job: ConversionJob, outputID: String, report: MetadataVerificationReport,
                                   expectation: MetadataValidator.Expectation, decisions: [MetadataWriteDecision],
                                   policy: MetadataPreservationPolicy, sourceURL: URL?) async -> PipelineOutcome {
        var report = report
        let validator = MetadataValidator(policy: policy)
        var rows = report.results.filter { $0.level == .file }

        guard let sourceProps = library.photosProperties(for: job.sourceAssetID),
              let newProps = library.photosProperties(for: outputID) else {
            report.outcome = .failed
            return PipelineOutcome(state: .failed, report: report,
                                   error: JobError(ReelMementoError.photosVerificationFailed("asset not found after save")))
        }
        rows += validator.comparePhotos(source: sourceProps, output: newProps, expectation: expectation, profile: job.profile)

        do {
            // Read in place (proven byte-identical to the stored resource), so Level 2 writes nothing and
            // can't run out of space. The file belongs to Photos: never modified or removed.
            let importedURL = try await loader.openOriginal(assetID: outputID) { _ in }.fileURL
            let imported = try await reader.read(fileURL: importedURL)
            var rpu: DolbyVisionRPU.Comparison?
            if let sourceURL { rpu = try? await Self.compareRPU(source: sourceURL, sourceInfo: report.source, output: importedURL) }
            rows += validator.compareFiles(source: report.source, output: imported, expectation: expectation,
                                           decisions: decisions, level: .importedFile, rpu: rpu)
            rows.append(await playback.verify(fileURL: importedURL, expectation: expectation, level: .importedFile, policy: policy))
            // Absent only when recovering after the original was offloaded to iCloud again.
            if let sourceURL {
                rows.append(await luminance.compare(source: sourceURL, output: importedURL, level: .importedFile, policy: policy))
            }
        } catch {
            rows.append(.init(level: .importedFile, field: .playback, key: nil, required: true, status: .unverifiable,
                              original: nil, converted: nil, detail: "Imported file could not be read back: \(error.localizedDescription)"))
        }

        report.results = rows
        let outcome = policy.evaluate(rows)
        report.outcome = outcome
        switch outcome {
        case .passed:
            return PipelineOutcome(state: .completedVerified, report: report, error: nil)
        case .passedWithWarnings:
            return PipelineOutcome(state: .completedWithWarnings, report: report, error: nil)
        case .failed:
            return PipelineOutcome(state: .failed, report: report,
                                   error: JobError(ReelMementoError.photosVerificationFailed("required checks failed")))
        }
    }

    /// Byte-level per-frame Dolby Vision comparison; nil when the source has no Dolby Vision.
    static func compareRPU(source: URL, sourceInfo: MetadataSnapshot, output: URL) async throws -> DolbyVisionRPU.Comparison? {
        guard sourceInfo.video?.dolbyVision != nil else { return nil }
        return DolbyVisionRPU.compare(source: try await DolbyVisionRPU.extract(fileURL: source),
                                      output: try await DolbyVisionRPU.extract(fileURL: output))
    }

    /// Only a strictly smaller output is worth adding to the library.
    static func shouldSave(originalSize: Int64, outputSize: Int64) -> Bool {
        outputSize < originalSize
    }
}
