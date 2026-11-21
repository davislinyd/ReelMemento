import AVFoundation
import XCTest
@testable import ReelMemento

final class ReliabilityTests: XCTestCase {

    func testJobStoreRoundTripPreservesCheckpoints() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("jobs.json")
        let store = JobStore(url: url)
        var job = ConversionJob(sourceAssetID: "A", sourceFilename: "IMG_1.MOV", profile: .default)
        job.state = .savingToPhotos
        job.savingStartedAt = Date(timeIntervalSince1970: 1_000)
        job.outputAssetID = "NEW"
        job.expectation = .init(displayWidth: 1080, displayHeight: 1920, codec: .hevc)
        await store.save([job])
        let loaded = await store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].state, .savingToPhotos)
        XCTAssertEqual(loaded[0].outputAssetID, "NEW")
        XCTAssertEqual(loaded[0].savingStartedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(loaded[0].expectation?.displayHeight, 1920)
    }

    func testCorruptJobFileLoadsEmptyInsteadOfCrashing() async throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("jobs.json")
        try Data("not json".utf8).write(to: url)
        let loaded = await JobStore(url: url).load()
        XCTAssertTrue(loaded.isEmpty)
    }

    func testStorageEstimatesAccountForPhotosCopy() {
        let out = StorageMonitor.estimatedOutputBytes(duration: 60, bitrate: 6_000_000)
        XCTAssertGreaterThan(out, 45_000_000)   // 60 s × 6 Mb/s = 45 MB before overhead
        let required = StorageMonitor.requiredBytes(sourceDownload: 0, estimatedOutput: out)
        XCTAssertEqual(required, out * 2 + StorageMonitor.safetyMargin)
    }

    func testInsufficientStorageIsActionableError() {
        let error = ReelMementoError.insufficientStorage(required: 2_000_000_000, available: 100_000_000)
        XCTAssertTrue(error.userMessage.contains("Free up space") || error.userMessage.contains("釋放空間"))
        XCTAssertThrowsError(try StorageMonitor().ensureSpace(required: Int64.max / 2))
    }

    func testFormatInspectorRejectsSpecialFormats() {
        func snap(codec: String, hdr: Bool = false, dv: Bool = false, videos: Int = 1) -> MetadataSnapshot {
            MetadataSnapshot(capturedAt: Date(), sourceAssetIdentifier: nil, filename: nil, containerType: nil, fileSize: nil,
                             captureDate: nil, captureDateRaw: nil, captureUTCOffsetSeconds: nil, location: nil, locationRaw: nil,
                             make: nil, model: nil, software: nil, durationSeconds: 1,
                             video: VideoTrackInfo(codec: codec, naturalWidth: 1920, naturalHeight: 1080, displayWidth: 1920,
                                                   displayHeight: 1080, rotationDegrees: 0, transform: .identity, nominalFrameRate: 30,
                                                   minFrameDurationSeconds: nil, estimatedDataRate: 0, colorPrimaries: nil,
                                                   transferFunction: nil, yCbCrMatrix: nil, isHDR: hdr, isDolbyVision: dv),
                             videoTrackCount: videos, audioTracks: [], timedMetadataTrackCount: 0, otherTrackCount: 0,
                             metadataItems: [], photos: nil)
        }
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1")))
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "avc1")))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "apch")))           // ProRes
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, dv: true)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "avc1", videos: 2)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "mp4v")))
        XCTAssertNotNil(FormatInspector.unsupportedReason(mediaSubtypes: .videoHighFrameRate))
        XCTAssertNotNil(FormatInspector.unsupportedReason(mediaSubtypes: .videoCinematic))
        XCTAssertNotNil(FormatInspector.unsupportedReason(mediaSubtypes: .spatialMedia))
        XCTAssertNil(FormatInspector.unsupportedReason(mediaSubtypes: .videoTimelapse))
    }

    func testMetadataWriterExclusionRules() {
        XCTAssertNotNil(MetadataWriter.exclusionReason(for: "mdta/com.apple.quicktime.content.identifier"))
        XCTAssertNotNil(MetadataWriter.exclusionReason(for: "mdta/com.apple.quicktime.live-photo.auto"))
        XCTAssertNotNil(MetadataWriter.exclusionReason(for: "mdta/encoder"))
        XCTAssertNotNil(MetadataWriter.exclusionReason(for: "udta/%A9too"))
        XCTAssertNil(MetadataWriter.exclusionReason(for: AVMetadataIdentifier.quickTimeMetadataCreationDate.rawValue))
        XCTAssertNil(MetadataWriter.exclusionReason(for: AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue))
        XCTAssertNil(MetadataWriter.exclusionReason(for: AVMetadataIdentifier.quickTimeMetadataModel.rawValue))
    }

    func testWriterPlanClassifiesEveryFixtureItem() async throws {
        let asset = AVURLAsset(url: try Fixture.landscape4KHEVC.url())
        let plan = try await MetadataWriter().plan(for: asset)
        let snapshot = try await MetadataReader().read(asset: asset)
        // Every source item has exactly one decision — nothing disappears silently.
        for item in snapshot.metadataItems {
            XCTAssertEqual(plan.decisions.filter { $0.identifier == item.identifier && $0.scope == item.scope }.count, 1,
                           "no decision for \(item.identifier ?? "?")")
        }
        XCTAssertTrue(plan.decisions.contains { $0.identifier == "mdta/encoder" && $0.disposition == .intentionallyExcluded })
        XCTAssertTrue(plan.decisions.contains { $0.identifier == AVMetadataIdentifier.quickTimeMetadataCreationDate.rawValue && $0.disposition == .written })
    }

    func testOutputFilenameKeepsOriginalBase() {
        XCTAssertEqual(VideoSaveService.outputFilename(original: "IMG_1234.MOV", profile: .default), "IMG_1234_RM1080p.MOV")
        XCTAssertEqual(VideoSaveService.outputFilename(original: nil, profile: .default), "Video_RM1080p.MOV")
    }

    func testOutputThatIsNotSmallerIsNotSaved() {
        XCTAssertTrue(ConversionPipeline.shouldSave(originalSize: 263_279, outputSize: 202_155))
        XCTAssertFalse(ConversionPipeline.shouldSave(originalSize: 263_279, outputSize: 314_981))  // device NoAudio case
        XCTAssertFalse(ConversionPipeline.shouldSave(originalSize: 1_000, outputSize: 1_000))
        let error = ReelMementoError.outputNotSmaller(original: 263_279, output: 314_981)
        XCTAssertEqual(error.code, "outputNotSmaller")
        XCTAssertFalse(error.userMessage.isEmpty)
    }
}
