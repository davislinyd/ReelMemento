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
}
