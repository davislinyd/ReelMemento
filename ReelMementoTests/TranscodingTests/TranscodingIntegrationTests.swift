import AVFoundation
import XCTest
@testable import ReelMemento

/// End-to-end Level-1 tests: synthetic fixture → VideoTranscoder → re-read → MetadataValidator.
final class TranscodingIntegrationTests: XCTestCase {

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = try makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        // Set TEST_RUNNER_RM_KEEP_OUTPUT=1 to keep outputs for independent inspection (e.g. ffprobe).
        if ProcessInfo.processInfo.environment["RM_KEEP_OUTPUT"] != nil {
            print("RM_OUTPUT_DIR=\(workDir.path)")
        } else {
            try? FileManager.default.removeItem(at: workDir)
        }
    }

    private struct Outcome {
        var source: MetadataSnapshot
        var output: MetadataSnapshot
        var rows: [MetadataComparisonResult]
        var result: TranscodeResult
        var verdict: VerificationOutcome
        func row(_ f: MetadataField) -> MetadataComparisonResult? { rows.first { $0.field == f } }
    }

    private func run(_ fixture: Fixture, _ profile: CompressionProfile) async throws -> Outcome {
        let src = try fixture.url()
        let out = workDir.appendingPathComponent("\(fixture.rawValue)-out.mov")
        let reader = MetadataReader()
        let source = try await reader.read(fileURL: src)
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: source), "fixture should be supported")
        let result = try await VideoTranscoder().transcode(source: src, output: out, profile: profile) { _ in }
        let output = try await reader.read(fileURL: out)
        let policy = MetadataPreservationPolicy(strictMode: profile.strictMode)
        var rows = MetadataValidator(policy: policy).compareFiles(
            source: source, output: output, expectation: result.expectation, decisions: result.writeDecisions)
        rows.append(await PlaybackVerifier().verify(fileURL: out, expectation: result.expectation, level: .file, policy: policy))
        rows.append(await LuminanceProbe().compare(source: src, output: out, level: .file, policy: policy))
        let verdict = policy.evaluate(rows)
        let problems = rows.filter { !$0.status.isAcceptable }.map { "\($0.field.rawValue)[\($0.key ?? "")]=\($0.status.rawValue) \($0.detail ?? "")" }
        if !problems.isEmpty { print("Non-acceptable rows for \(fixture.rawValue):\n" + problems.joined(separator: "\n")) }
        return Outcome(source: source, output: output, rows: rows, result: result, verdict: verdict)
    }

    func testLandscape4KToHEVC1080pPreservesMetadata() async throws {
        let o = try await run(.landscape4KHEVC, .default)
        XCTAssertEqual(o.verdict, .passed)
        XCTAssertEqual(o.output.video?.displayWidth, 1920)
        XCTAssertEqual(o.output.video?.displayHeight, 1080)
        XCTAssertTrue(OutputCodec.hevc.fourCCs.contains(o.output.video?.codec ?? ""))
        XCTAssertEqual(o.row(.captureDate)?.status, .preserved)
        XCTAssertEqual(o.row(.captureUTCOffset)?.status, .preserved)
        XCTAssertEqual(o.output.captureUTCOffsetSeconds, 8 * 3600)
        XCTAssertEqual(o.row(.location)?.status, .preserved)
        XCTAssertEqual(o.row(.altitude)?.status, .preserved)
        XCTAssertEqual(o.row(.make)?.status, .preserved)
        XCTAssertEqual(o.row(.model)?.status, .preserved)
        XCTAssertEqual(o.row(.audioTracks)?.status, .preserved)
        XCTAssertEqual(o.row(.playback)?.status, .preserved)
        XCTAssertEqual(o.row(.resolution)?.status, .changedAsExpected)
        // High-bitrate source → output must be smaller.
        let inSize = try XCTUnwrap(o.source.fileSize), outSize = try XCTUnwrap(o.output.fileSize)
        XCTAssertLessThan(outSize, inSize)
    }

    func testPortrait4KH264ToHEVC1080pKeepsOrientation() async throws {
        let o = try await run(.portrait4KH264, .default)
        XCTAssertEqual(o.verdict, .passed)
        XCTAssertEqual(o.source.video?.rotationDegrees, 90)
        XCTAssertEqual(o.output.video?.rotationDegrees, 90)
        XCTAssertEqual(o.output.video?.displayWidth, 1080)
        XCTAssertEqual(o.output.video?.displayHeight, 1920)
        XCTAssertEqual(o.output.video?.naturalWidth, 1920)   // pixels stay unrotated
        XCTAssertEqual(o.row(.videoCodec)?.status, .changedAsExpected)
        XCTAssertEqual(o.row(.frameRate)?.status, .preserved)
        XCTAssertEqual(o.output.captureUTCOffsetSeconds, -7 * 3600)
        XCTAssertEqual(o.row(.playback)?.status, .preserved)
    }

    func testH264OutputAnd1080pSourceIsNotUpscaled() async throws {
        var profile = CompressionProfile.default
        profile.codec = .h264
        let o = try await run(.noGPS1080H264, profile)
        XCTAssertEqual(o.verdict, .passed)
        XCTAssertEqual(o.output.video?.displayWidth, 1920)
        XCTAssertEqual(o.row(.resolution)?.status, .preserved)
        XCTAssertTrue(OutputCodec.h264.fourCCs.contains(o.output.video?.codec ?? ""))
        XCTAssertEqual(o.row(.location)?.status, .notPresentInSource)
        XCTAssertNil(o.output.location, "no GPS must be invented")
    }

    func testDownscaleTo720p() async throws {
        var profile = CompressionProfile.default
        profile.resolution = .p720
        let o = try await run(.portrait4KH264, profile)
        XCTAssertEqual(o.output.video?.displayWidth, 720)
        XCTAssertEqual(o.output.video?.displayHeight, 1280)
        XCTAssertEqual(o.verdict, .passed)
    }

    func testSourceWithoutAudioStaysWithoutAudio() async throws {
        let o = try await run(.noAudio1080HEVC, .default)
        XCTAssertEqual(o.row(.audioTracks)?.status, .notPresentInSource)
        XCTAssertTrue(o.output.audioTracks.isEmpty)
        XCTAssertEqual(o.verdict, .passed)
    }

    func testHLGSourceStaysTenBitHLGWithHEVC() async throws {
        let o = try await run(.hdrHLG4K, .default)
        let src = try XCTUnwrap(o.source.video), out = try XCTUnwrap(o.output.video)
        print("HDR source: \(src.dynamicRangeDescription)  output: \(out.dynamicRangeDescription)  bitrate \(o.result.targetBitrate)")
        print("luminance: \(o.row(.luminance)?.original ?? "-") → \(o.row(.luminance)?.converted ?? "-") \(o.row(.luminance)?.detail ?? "")")
        XCTAssertTrue(src.isHLG)
        XCTAssertEqual(src.bitDepth, 10)
        XCTAssertTrue(out.isHLG)
        XCTAssertEqual(out.bitDepth, 10)
        XCTAssertEqual(out.colorPrimaries, src.colorPrimaries)
        XCTAssertEqual(o.row(.hdr)?.status, .preserved)
        XCTAssertTrue(o.row(.hdr)?.required == true)
        XCTAssertEqual(o.row(.luminance)?.status, .preserved)
        // The fixture has no Dolby Vision, so the encoder regenerates it even though the default is preserve.
        XCTAssertEqual(o.result.hdrMetadata, .regenerate)
        XCTAssertEqual(o.output.video?.displayWidth, 1920)
        XCTAssertNotEqual(o.verdict, .failed)
    }

    func testHLGSourceIsRejectedForH264() async throws {
        let snapshot = try await MetadataReader().read(fileURL: try Fixture.hdrHLG4K.url())
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snapshot, codec: .h264))
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snapshot, codec: .hevc))
    }

    func testCancellationLeavesSourceUntouchedAndRemovesOutput() async throws {
        let src = try Fixture.landscape4KHEVC.url()
        let before = try Data(contentsOf: src)
        let out = workDir.appendingPathComponent("cancel.mov")
        let task = Task {
            try await VideoTranscoder().transcode(source: src, output: out, profile: .default) { _ in }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            // A very fast device may finish before cancellation lands; that is not a failure.
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
        XCTAssertEqual(try Data(contentsOf: src), before, "source must never change")
    }

    func testHotDeviceHoldsEncodeUntilNominal() async throws {
        let src = try Fixture.noAudio1080HEVC.url()
        let out = workDir.appendingPathComponent("thermal.mov")
        let state = OSAllocatedUnfairLockBox<ProcessInfo.ThermalState>(.serious)
        var transcoder = VideoTranscoder()
        transcoder.thermalGate = await ThermalGate(state: { state.value }, interval: 0.01)
        let gate = transcoder.thermalGate!
        let progressed = OSAllocatedUnfairLockBox<Double>(0)
        let configured = transcoder
        let task = Task {
            try await configured.transcode(source: src, output: out, profile: .default) { progressed.value = $0 }
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(progressed.value, 0, "no frame may be encoded while hot")
        let pausedWhileHot = await gate.isPaused
        XCTAssertTrue(pausedWhileHot)
        state.value = .fair
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(progressed.value, 0, "fair is not cool enough to resume")
        state.value = .nominal
        let result = try await task.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        let pausedAfter = await gate.isPaused
        XCTAssertFalse(pausedAfter)
    }

    func testCancellationEndsThermalPause() async throws {
        let src = try Fixture.noAudio1080HEVC.url()
        let out = workDir.appendingPathComponent("thermal-cancel.mov")
        var transcoder = VideoTranscoder()
        transcoder.thermalGate = await ThermalGate(state: { .critical }, interval: 0.01)
        let configured = transcoder
        let task = Task {
            try await configured.transcode(source: src, output: out, profile: .default) { _ in }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a job paused for heat must not finish")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }

    // MARK: Timed metadata

    /// Writes a 1 s 640×360 H.264 movie with two timed metadata tracks describing the video:
    /// a custom per-frame track (must be copied) and a Live Photo still-image-time track (excluded).
    private func makeMovieWithTimedMetadata() async throws -> URL {
        let url = workDir.appendingPathComponent("timed.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360,
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360,
        ])
        writer.add(video)
        func metadataInput(_ identifier: String) -> (AVAssetWriterInput, AVAssetWriterInputMetadataAdaptor) {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: identifier,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_UTF8 as String,
            ]
            var desc: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
                                                                        metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
            writer.add(input)
            input.addTrackAssociation(withTrackOf: video, type: AVAssetTrack.AssociationType.metadataReferent.rawValue)
            return (input, AVAssetWriterInputMetadataAdaptor(assetWriterInput: input))
        }
        let custom = metadataInput("mdta/com.reelmemento.test.frame-note")
        let still = metadataInput("mdta/com.apple.quicktime.still-image-time")
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            let t = CMTime(value: CMTimeValue(frame), timescale: 30)
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pixels.pixelBufferPool!, &buffer)
            XCTAssertTrue(pixels.append(buffer!, withPresentationTime: t))
            for (input, adaptor, value) in [(custom.0, custom.1, "frame \(frame)"), (still.0, still.1, "still")] where frame % 10 == 0 {
                let item = AVMutableMetadataItem()
                item.identifier = AVMetadataIdentifier(rawValue: input === custom.0 ? "mdta/com.reelmemento.test.frame-note"
                                                                                       : "mdta/com.apple.quicktime.still-image-time")
                item.dataType = kCMMetadataBaseDataType_UTF8 as String
                item.value = value as NSString
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(adaptor.append(AVTimedMetadataGroup(items: [item],
                    timeRange: CMTimeRange(start: t, duration: CMTime(value: 10, timescale: 30)))))
            }
        }
        [video, custom.0, still.0].forEach { $0.markAsFinished() }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return url
    }

    func testTimedMetadataTracksAreCopiedByteForByte() async throws {
        let src = try await makeMovieWithTimedMetadata()
        let source = try await MetadataReader().read(fileURL: src)
        XCTAssertEqual(source.timedMetadataTrackCount, 2)
        XCTAssertTrue(source.timedMetadataTracks?.allSatisfy(\.describesVideo) == true)

        let out = workDir.appendingPathComponent("timed-out.mov")
        let result = try await VideoTranscoder().transcode(source: src, output: out, profile: .default) { _ in }
        let output = try await MetadataReader().read(fileURL: out)
        let validator = MetadataValidator(policy: MetadataPreservationPolicy(strictMode: true))
        let row = validator.compareTimedMetadata(source: source, output: output, decisions: result.writeDecisions)
        print("timed metadata: \(row.0) \(row.1 ?? "")")
        XCTAssertEqual(output.timedMetadataTrackCount, 1, "only the custom track is copied")
        let copied = try XCTUnwrap(output.timedMetadataTracks?.first)
        let original = try XCTUnwrap(source.timedMetadataTracks?.first { $0.identifiers == copied.identifiers })
        XCTAssertEqual(copied.identifiers, ["mdta/com.reelmemento.test.frame-note"])
        XCTAssertEqual(copied.digest, original.digest)
        XCTAssertTrue(copied.describesVideo)
        XCTAssertEqual(row.0, .changedAsExpected)   // all copyable tracks identical; Live Photo track excluded
        XCTAssertTrue(result.writeDecisions.contains { $0.scope == "timedMetadataTrack" && $0.disposition == .intentionallyExcluded })
    }
}
