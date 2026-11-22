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
        // Reports hold exact GPS values: the queue file stays out of device backups.
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testProfileWithoutQualityDecodesAsStandard() throws {
        // Shape of a profile persisted in jobs.json before the quality level existed.
        let legacy = #"{"resolution":"p720","codec":"h264","strictMode":false,"preserveFavorite":true,"preserveAlbums":false}"#
        let p = try JSONDecoder().decode(CompressionProfile.self, from: Data(legacy.utf8))
        XCTAssertEqual(p.quality, .standard)
        XCTAssertEqual(p.resolution, .p720)
        XCTAssertEqual(p.codec, .h264)
        XCTAssertFalse(p.strictMode)
        XCTAssertFalse(p.preserveAlbums)
        var compact = CompressionProfile.default; compact.quality = .compact; compact.resolution = .p1440
        XCTAssertEqual(try JSONDecoder().decode(CompressionProfile.self, from: JSONEncoder().encode(compact)), compact)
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

    func testOnlyICloudOriginalNeedsSourceSpace() {
        // Read in place: a local original needs no extra space, an iCloud-only one is downloaded once.
        XCTAssertEqual(StorageMonitor.sourceDownloadBytes(localSize: nil, estimate: 1_000), 1_000)
        XCTAssertEqual(StorageMonitor.sourceDownloadBytes(localSize: 700, estimate: 1_000), 0)
    }

    func testOwnWritesNeedReallyFreeSpace() {
        let m = StorageMonitor.safetyMargin
        // Enough including purgeable space, enough really free → no shortfall.
        XCTAssertNil(StorageMonitor.shortfall(required: 5_000, ownWrites: 1_000, available: 9_000 + m, free: 1_000 + m))
        // Purgeable space doesn't help the app's own writes: real free space decides.
        let s = StorageMonitor.shortfall(required: 5_000, ownWrites: 1_000, available: 9_000 + m, free: 500)
        XCTAssertEqual(s?.required, 1_000 + m)
        XCTAssertEqual(s?.available, 500)
        // Total need (including Photos' copies) is still checked against the larger capacity.
        let t = StorageMonitor.shortfall(required: 5_000, ownWrites: 1_000, available: 4_000, free: 4_000)
        XCTAssertEqual(t?.required, 5_000)
        XCTAssertEqual(t?.available, 4_000)
    }

    func testDiskFullErrorsAreRecognized() {
        XCTAssertTrue(StorageMonitor.isOutOfSpace(AVError(.diskFull)))
        XCTAssertTrue(StorageMonitor.isOutOfSpace(CocoaError(.fileWriteOutOfSpace)))
        XCTAssertTrue(StorageMonitor.isOutOfSpace(POSIXError(.ENOSPC)))
        // AVAssetWriter often wraps the POSIX error in a generic AVFoundation error.
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        XCTAssertTrue(StorageMonitor.isOutOfSpace(wrapped))
        XCTAssertFalse(StorageMonitor.isOutOfSpace(AVError(.unknown)))
        XCTAssertFalse(StorageMonitor.isOutOfSpace(CocoaError(.fileWriteNoPermission)))
    }

    func testWriteGuardStopsBeforeTheDiskIsFull() {
        final class Free: @unchecked Sendable { var value: Int64? = 1_000_000_000 }
        let free = Free()
        let guardrail = StorageMonitor.WriteGuard(interval: 3) { free.value }
        XCTAssertTrue(guardrail.hasRoom(fraction: 0.1))
        XCTAssertNil(guardrail.trippedFree)
        free.value = StorageMonitor.WriteGuard.minimumFree - 1
        XCTAssertTrue(guardrail.hasRoom(fraction: 0.2))    // checked only every 3rd call
        XCTAssertFalse(guardrail.hasRoom(fraction: 0.5))
        XCTAssertEqual(guardrail.trippedFree, StorageMonitor.WriteGuard.minimumFree - 1)
        XCTAssertEqual(guardrail.progress, 0.5)
        free.value = 10_000_000_000
        XCTAssertFalse(guardrail.hasRoom(fraction: 0.6))    // stays stopped
        XCTAssertEqual(guardrail.progress, 0.5)
        // Progress is kept on every call, so a disk that fills up between checks can still be projected.
        let running = StorageMonitor.WriteGuard(interval: 1_000) { 0 }
        XCTAssertTrue(running.hasRoom(fraction: 0.3))
        XCTAssertTrue(running.hasRoom(fraction: 0.4))
        XCTAssertEqual(running.progress, 0.4)
        XCTAssertNil(running.trippedFree)
        // Unknown capacity never stops a write.
        let unknown = StorageMonitor.WriteGuard(interval: 1) { nil }
        XCTAssertTrue(unknown.hasRoom(fraction: 0.5))
    }

    func testSpaceNeededProjectsAnOutputLargerThanEstimated() {
        let m = StorageMonitor.safetyMargin
        // Half written, 600 so far → 1 200 for the whole video, more than the 1 000 estimate.
        XCTAssertEqual(StorageMonitor.spaceNeeded(written: 600, estimated: 1_000, fraction: 0.5), 1_200 + m)
        // Too early to project: estimate or what is written, whichever is larger.
        XCTAssertEqual(StorageMonitor.spaceNeeded(written: 50, estimated: 1_000, fraction: 0.01), 1_000 + m)
        XCTAssertEqual(StorageMonitor.spaceNeeded(written: 1_500, estimated: 1_000, fraction: 0), 1_500 + m)
    }

    func testInsufficientStorageIsActionableError() {
        let error = ReelMementoError.insufficientStorage(required: 2_000_000_000, available: 100_000_000)
        XCTAssertTrue(error.userMessage.contains("Free up space") || error.userMessage.contains("釋放空間"))
        XCTAssertThrowsError(try StorageMonitor().ensureSpace(required: Int64.max / 2, ownWrites: 0))
    }

    func testFormatInspectorRejectsSpecialFormats() {
        func snap(codec: String, hdr: Bool = false, dv: Bool = false, videos: Int = 1,
                  transfer: String? = nil, dvConfig: DolbyVisionConfig? = nil) -> MetadataSnapshot {
            MetadataSnapshot(capturedAt: Date(), sourceAssetIdentifier: nil, filename: nil, containerType: nil, fileSize: nil,
                             captureDate: nil, captureDateRaw: nil, captureUTCOffsetSeconds: nil, location: nil, locationRaw: nil,
                             make: nil, model: nil, software: nil, durationSeconds: 1,
                             video: VideoTrackInfo(codec: codec, naturalWidth: 1920, naturalHeight: 1080, displayWidth: 1920,
                                                   displayHeight: 1080, rotationDegrees: 0, transform: .identity, nominalFrameRate: 30,
                                                   minFrameDurationSeconds: nil, estimatedDataRate: 0, colorPrimaries: nil,
                                                   transferFunction: transfer, yCbCrMatrix: nil, isHDR: hdr, isDolbyVision: dv,
                                                   bitDepth: hdr ? 10 : 8, dolbyVision: dvConfig),
                             videoTrackCount: videos, audioTracks: [], timedMetadataTrackCount: 0, otherTrackCount: 0,
                             metadataItems: [], photos: nil)
        }
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1")))
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "avc1")))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "apch")))           // ProRes
        let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let dv84 = DolbyVisionConfig(profile: 8, level: 5, rpuPresent: true, compatibilityID: 4)
        let dv5 = DolbyVisionConfig(profile: 5, level: 5, rpuPresent: true, compatibilityID: 0)
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, transfer: hlg), codec: .hevc))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, transfer: hlg), codec: .h264))
        XCTAssertNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, dv: true, transfer: hlg, dvConfig: dv84)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "dvh1", hdr: true, dv: true, transfer: pq, dvConfig: dv5)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, transfer: pq)))
        XCTAssertNotNil(FormatInspector.unsupportedReason(snapshot: snap(codec: "hvc1", hdr: true, dv: true)))   // DV without record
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
        var p = CompressionProfile.default
        p.resolution = .p2160
        XCTAssertEqual(VideoSaveService.outputFilename(original: "IMG_1.MOV", profile: p), "IMG_1_RM2160p.MOV")
        p.resolution = .p1440
        XCTAssertEqual(VideoSaveService.outputFilename(original: "IMG_1.MOV", profile: p), "IMG_1_RM1440p.MOV")
        p.resolution = .p540
        XCTAssertEqual(VideoSaveService.outputFilename(original: "IMG_1.MOV", profile: p), "IMG_1_RM540p.MOV")
    }

    func testOutputThatIsNotSmallerIsNotSaved() {
        XCTAssertTrue(ConversionPipeline.shouldSave(originalSize: 263_279, outputSize: 202_155))
        XCTAssertFalse(ConversionPipeline.shouldSave(originalSize: 263_279, outputSize: 314_981))  // device NoAudio case
        XCTAssertFalse(ConversionPipeline.shouldSave(originalSize: 1_000, outputSize: 1_000))
        let error = ReelMementoError.outputNotSmaller(original: 263_279, output: 314_981)
        XCTAssertEqual(error.code, "outputNotSmaller")
        XCTAssertFalse(error.userMessage.isEmpty)
    }

    func testDolbyVisionRecordParsing() {
        // dvcC of an iPhone 15 Pro recording: version 1.0, profile 8, level 5? → bytes 01 00 10 2D 40 …
        let record = Data([0x01, 0x00, 0x10, 0x2D, 0x40, 0, 0, 0])
        let dv = DolbyVisionConfig(record: record)
        XCTAssertEqual(dv?.profile, 8)
        XCTAssertEqual(dv?.level, 5)
        XCTAssertEqual(dv?.rpuPresent, true)
        XCTAssertEqual(dv?.compatibilityID, 4)
        XCTAssertEqual(dv?.isHLGCompatible, true)
    }

    func testQualityAdvisorFlagsRiskyConversions() {
        func video(w: Int, h: Int, rate: Double, dv: Bool = false) -> VideoTrackInfo {
            VideoTrackInfo(codec: "hvc1", naturalWidth: w, naturalHeight: h, displayWidth: w, displayHeight: h,
                           rotationDegrees: 0, transform: .identity, nominalFrameRate: 30, minFrameDurationSeconds: nil,
                           estimatedDataRate: rate, colorPrimaries: nil,
                           transferFunction: dv ? kCVImageBufferTransferFunction_ITU_R_2100_HLG as String : nil,
                           yCbCrMatrix: nil, isHDR: dv, isDolbyVision: dv, bitDepth: dv ? 10 : 8,
                           dolbyVision: dv ? DolbyVisionConfig(profile: 8, level: 5, rpuPresent: true, compatibilityID: 4) : nil)
        }
        // Typical iPhone 4K → 1080p: no warning.
        XCTAssertEqual(QualityAdvisor.assess(video: video(w: 3840, h: 2160, rate: 45_000_000), profile: .default, hdrMetadataMode: .preserveOriginal), [])
        // Device case: 1080p at ~1 Mb/s is already below the normal 1080p target.
        XCTAssertTrue(QualityAdvisor.assess(video: video(w: 1920, h: 1080, rate: 1_050_000), profile: .default).contains {
            if case .alreadyCompressed = $0 { true } else { false } })
        // The "already compressed" check follows the selected quality level (1080p targets:
        // compact 4.35, standard 6.22, high 8.71 Mb/s; a 6 Mb/s source is capped at 5.4 Mb/s).
        func compressed(_ q: QualityLevel) -> Bool {
            var p = CompressionProfile.default; p.quality = q
            return QualityAdvisor.assess(video: video(w: 1920, h: 1080, rate: 6_000_000), profile: p).contains {
                if case .alreadyCompressed = $0 { true } else { false } }
        }
        XCTAssertFalse(compressed(.compact))
        XCTAssertTrue(compressed(.standard))
        XCTAssertTrue(compressed(.high))
        // 4K → 720p is a large downscale.
        var p720 = CompressionProfile.default; p720.resolution = .p720
        XCTAssertTrue(QualityAdvisor.assess(video: video(w: 3840, h: 2160, rate: 45_000_000), profile: p720).contains(
            .largeDownscale(from: "3840×2160", to: "1280×720")))
        // Dolby Vision regenerated is announced; preserved is not.
        XCTAssertTrue(QualityAdvisor.assess(video: video(w: 3840, h: 2160, rate: 45_000_000, dv: true), profile: .default,
                                            hdrMetadataMode: .regenerate).contains(.dolbyVisionRegenerated))
        XCTAssertFalse(QualityAdvisor.assess(video: video(w: 3840, h: 2160, rate: 45_000_000, dv: true), profile: .default,
                                             hdrMetadataMode: .preserveOriginal).contains(.dolbyVisionRegenerated))
    }

    func testRPUExtractionFindsNALType62() {
        // Two NAL units with 4-byte lengths: a slice (type 1) and a Dolby Vision RPU (type 62 → 0x7C 0x01).
        let slice: [UInt8] = [0x02, 0x01, 0xAA, 0xBB]
        let rpu: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0x09]
        let sample = Data([0, 0, 0, UInt8(slice.count)] + slice + [0, 0, 0, UInt8(rpu.count)] + rpu)
        XCTAssertEqual(DolbyVisionRPU.rpu(in: sample, lengthSize: 4), Data(rpu))
        XCTAssertNil(DolbyVisionRPU.rpu(in: Data([0, 0, 0, 4] + slice), lengthSize: 4))
    }

    func testDolbyVisionRowNeedsByteLevelEvidence() {
        let dv = DolbyVisionConfig(profile: 8, level: 5, rpuPresent: true, compatibilityID: 4)
        let v = VideoTrackInfo(codec: "hvc1", naturalWidth: 1920, naturalHeight: 1080, displayWidth: 1920, displayHeight: 1080,
                               rotationDegrees: 0, transform: .identity, nominalFrameRate: 60, minFrameDurationSeconds: nil,
                               estimatedDataRate: 0, colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil,
                               isHDR: true, isDolbyVision: true, bitDepth: 10, dolbyVision: dv)
        let validator = MetadataValidator(policy: MetadataPreservationPolicy(strictMode: true))
        let all = DolbyVisionRPU.Comparison(sourceFrames: 657, sourceFramesWithRPU: 657, outputFrames: 657,
                                            outputFramesWithRPU: 657, identicalFrames: 657)
        var partial = all; partial.identicalFrames = 600
        XCTAssertEqual(validator.compareDolbyVision(v, v, mode: .preserveOriginal, rpu: all).0, .preserved)
        XCTAssertEqual(validator.compareDolbyVision(v, v, mode: .preserveOriginal, rpu: partial).0, .mismatched)
        XCTAssertEqual(validator.compareDolbyVision(v, v, mode: .preserveOriginal, rpu: nil).0, .unverifiable)
        XCTAssertEqual(validator.compareDolbyVision(v, v, mode: .regenerate, rpu: nil).0, .changedAsExpected)
    }

    func testOutputFilenamesAreRecognizedForEveryPreset() {
        for preset in ResolutionPreset.allCases {
            var profile = CompressionProfile.default
            profile.resolution = preset
            let name = VideoSaveService.outputFilename(original: "IMG_1234.MOV", profile: profile)
            XCTAssertTrue(VideoSaveService.isOutputFilename(name))
            XCTAssertEqual(VideoSaveService.sourceBaseName(ofOutput: name), "IMG_1234")
            XCTAssertEqual(VideoSaveService.sourceBaseName(ofOutput: name.lowercased()), "img_1234")
        }
        XCTAssertNil(VideoSaveService.sourceBaseName(ofOutput: "IMG_1234.MOV"))
        XCTAssertFalse(VideoSaveService.isOutputFilename("IMG_1234.MOV"))
        XCTAssertFalse(VideoSaveService.isOutputFilename("FARM.MOV"))
    }

    func testRecoveryNameRulesOnlyMatchTestItems() {
        #if DEBUG
        XCTAssertTrue(FixtureHarness.isFixtureName("RM_4K_Landscape_HEVC_30fps.mov"))
        XCTAssertTrue(FixtureHarness.isOutputName("RM_4K_Landscape_HEVC_30fps_RM1080p.MOV"))
        XCTAssertTrue(FixtureHarness.isOutputName("RM_4K_Landscape_HEVC_30fps_RM540p.MOV"))
        XCTAssertTrue(FixtureHarness.isOutputName("RM_4K_Landscape_HEVC_30fps_RM1440p.MOV"))
        // Copies of real videos may be the user's only remaining copy: never matched for deletion.
        XCTAssertFalse(FixtureHarness.isOutputName("IMG_1234_RM720p.MOV"))
        XCTAssertFalse(FixtureHarness.isFixtureName("IMG_1234.MOV"))
        XCTAssertFalse(FixtureHarness.isOutputName("IMG_1234.MOV"))
        XCTAssertFalse(FixtureHarness.isOutputName("FARM_trip.MOV"))
        XCTAssertFalse(FixtureHarness.isFixtureName("rm_notes.mov"))
        #endif
    }
}
