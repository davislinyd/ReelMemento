import XCTest
@testable import ReelMemento

final class MetadataValidatorTests: XCTestCase {

    private let expectation = MetadataValidator.Expectation(displayWidth: 1920, displayHeight: 1080, codec: .hevc)

    private func snapshot(date: String? = "2025-08-15T14:30:00+0800",
                          iso: String? = "+25.0330+121.5654+010.000/",
                          make: String? = "Apple", model: String? = "iPhone 15 Pro",
                          width: Int = 3840, height: Int = 2160, codec: String = "hvc1",
                          duration: Double = 10, audio: Int = 1) -> MetadataSnapshot {
        let parsed = date.flatMap(MetadataNormalizer.parseCaptureDate)
        let loc = iso.flatMap(MetadataNormalizer.parseISO6709)
        return MetadataSnapshot(
            capturedAt: Date(), sourceAssetIdentifier: nil, filename: "IMG_0001.MOV", containerType: nil, fileSize: 1000,
            captureDate: parsed?.date, captureDateRaw: date, captureUTCOffsetSeconds: parsed?.utcOffsetSeconds,
            location: loc, locationRaw: iso, make: make, model: model, software: "17.0",
            durationSeconds: duration,
            video: VideoTrackInfo(codec: codec, naturalWidth: width, naturalHeight: height,
                                  displayWidth: width, displayHeight: height, rotationDegrees: 0, transform: .identity,
                                  nominalFrameRate: 30, minFrameDurationSeconds: 1.0 / 30, estimatedDataRate: 0,
                                  colorPrimaries: nil, transferFunction: nil, yCbCrMatrix: nil, isHDR: false, isDolbyVision: false),
            videoTrackCount: 1,
            audioTracks: Array(repeating: AudioTrackInfo(formatID: "aac ", channelCount: 2, sampleRate: 48000), count: audio),
            timedMetadataTrackCount: 0, otherTrackCount: 0, metadataItems: [], photos: nil)
    }

    private func compare(_ src: MetadataSnapshot, _ out: MetadataSnapshot, strict: Bool = true) -> ([MetadataComparisonResult], VerificationOutcome) {
        let policy = MetadataPreservationPolicy(strictMode: strict)
        let rows = MetadataValidator(policy: policy).compareFiles(source: src, output: out, expectation: expectation, decisions: [])
        return (rows, policy.evaluate(rows))
    }

    private func status(_ rows: [MetadataComparisonResult], _ f: MetadataField) -> ComparisonStatus? {
        rows.first { $0.field == f }?.status
    }

    func testIdenticalMetadataPasses() {
        let (rows, outcome) = compare(snapshot(), snapshot(width: 1920, height: 1080))
        XCTAssertEqual(outcome, .passed)
        XCTAssertEqual(status(rows, .captureDate), .preserved)
        XCTAssertEqual(status(rows, .resolution), .changedAsExpected)
    }

    func testEquivalentDateInOtherZoneKeepsInstantButFlagsOffset() {
        let (rows, outcome) = compare(snapshot(), snapshot(date: "2025-08-15T06:30:00Z", width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .captureDate), .preserved, "same absolute instant")
        XCTAssertEqual(status(rows, .captureUTCOffset), .mismatched, "original offset lost")
        XCTAssertEqual(outcome, .passedWithWarnings)
    }

    func testMissingDateFailsStrict() {
        let (rows, outcome) = compare(snapshot(), snapshot(date: nil, width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .captureDate), .missing)
        XCTAssertEqual(outcome, .failed)
    }

    func testMissingDateIsWarningInNonStrict() {
        let (_, outcome) = compare(snapshot(), snapshot(date: nil, width: 1920, height: 1080), strict: false)
        XCTAssertEqual(outcome, .passedWithWarnings)
    }

    func testShiftedDateIsMismatch() {
        let (rows, outcome) = compare(snapshot(), snapshot(date: "2025-08-15T14:30:01+0800", width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .captureDate), .mismatched)
        XCTAssertEqual(outcome, .failed)
    }

    func testGPSLostFailsStrict() {
        let (rows, outcome) = compare(snapshot(), snapshot(iso: nil, width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .location), .missing)
        XCTAssertEqual(status(rows, .altitude), .missing)
        XCTAssertEqual(outcome, .failed)
    }

    func testGPSMovedBeyondToleranceIsMismatch() {
        let (rows, _) = compare(snapshot(), snapshot(iso: "+25.0340+121.5654+010.000/", width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .location), .mismatched)
    }

    func testAltitudeChangeDetected() {
        let (rows, _) = compare(snapshot(), snapshot(iso: "+25.0330+121.5654+012.000/", width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .location), .preserved)
        XCTAssertEqual(status(rows, .altitude), .mismatched)
    }

    func testSourceWithoutGPSIsNotPresentNotMissing() {
        let (rows, outcome) = compare(snapshot(iso: nil), snapshot(iso: nil, width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .location), .notPresentInSource)
        XCTAssertEqual(outcome, .passed)
    }

    func testInventedGPSIsFlagged() {
        let (rows, _) = compare(snapshot(iso: nil), snapshot(width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .location), .mismatched)
    }

    func testCameraModelMismatchFailsStrict() {
        let (rows, outcome) = compare(snapshot(), snapshot(model: "iPhone 14", width: 1920, height: 1080))
        XCTAssertEqual(status(rows, .model), .mismatched)
        XCTAssertEqual(outcome, .failed)
    }

    func testAudioLossFailsEvenInNonStrictMode() {
        let (rows, outcome) = compare(snapshot(), snapshot(width: 1920, height: 1080, audio: 0), strict: false)
        XCTAssertEqual(status(rows, .audioTracks), .missing)
        XCTAssertEqual(outcome, .failed)
    }

    func testWrongCodecFailsEvenInNonStrictMode() {
        let (rows, outcome) = compare(snapshot(), snapshot(width: 1920, height: 1080, codec: "avc1"), strict: false)
        XCTAssertEqual(status(rows, .videoCodec), .mismatched)
        XCTAssertEqual(outcome, .failed)
    }

    func testWrongResolutionFails() {
        let (rows, outcome) = compare(snapshot(), snapshot(width: 1280, height: 720))
        XCTAssertEqual(status(rows, .resolution), .mismatched)
        XCTAssertEqual(outcome, .failed)
    }

    func testDurationToleranceIsOneFrame() {
        let (ok, _) = compare(snapshot(), snapshot(width: 1920, height: 1080, duration: 10 + 1.0 / 30 - 0.001))
        XCTAssertEqual(status(ok, .duration), .preserved)
        let (bad, _) = compare(snapshot(), snapshot(width: 1920, height: 1080, duration: 10.1))
        XCTAssertEqual(status(bad, .duration), .mismatched)
    }

    func testAdditionalItemDispositionsAreReported() {
        var src = snapshot()
        src.metadataItems = [
            RawMetadataItem(scope: "asset", keySpace: "mdta", identifier: "mdta/com.example.kept", dataType: nil,
                            extendedLanguageTag: nil, locale: nil, stringValue: "v", numberValue: nil, dateValue: nil, dataLength: nil),
            RawMetadataItem(scope: "asset", keySpace: "mdta", identifier: "mdta/com.example.dropped", dataType: nil,
                            extendedLanguageTag: nil, locale: nil, stringValue: "x", numberValue: nil, dateValue: nil, dataLength: nil),
            RawMetadataItem(scope: "asset", keySpace: "itsk", identifier: "itsk/foo", dataType: nil,
                            extendedLanguageTag: nil, locale: nil, stringValue: "y", numberValue: nil, dateValue: nil, dataLength: nil),
        ]
        var out = snapshot(width: 1920, height: 1080)
        out.metadataItems = [src.metadataItems[0]]
        let decisions: [MetadataWriteDecision] = [
            .init(scope: "asset", identifier: "mdta/com.example.kept", disposition: .written, reason: nil),
            .init(scope: "asset", identifier: "mdta/com.example.dropped", disposition: .written, reason: nil),
            .init(scope: "asset", identifier: "itsk/foo", disposition: .incompatible, reason: "test"),
        ]
        let policy = MetadataPreservationPolicy(strictMode: true)
        let rows = MetadataValidator(policy: policy).compareFiles(source: src, output: out, expectation: expectation, decisions: decisions)
        let extra = rows.filter { $0.field == .additionalMetadata }
        XCTAssertEqual(extra.first { $0.key == "asset:mdta/com.example.kept" }?.status, .preserved)
        XCTAssertEqual(extra.first { $0.key == "asset:mdta/com.example.dropped" }?.status, .missing, "written but rejected must not vanish silently")
        XCTAssertEqual(extra.first { $0.key == "asset:itsk/foo" }?.status, .unsupported)
        XCTAssertEqual(policy.evaluate(rows), .passedWithWarnings, "best-effort fields warn, not fail")
    }

    // MARK: Photos level

    private func photos(date: Date? = Date(timeIntervalSince1970: 1_755_239_400), lat: Double? = 25.033,
                        fav: Bool = false, w: Int = 1920, h: Int = 1080) -> PhotosProperties {
        PhotosProperties(localIdentifier: UUID().uuidString, creationDate: date,
                         location: lat.map { GeoLocation(latitude: $0, longitude: 121.5654, altitude: 10, rawISO6709: nil) },
                         isFavorite: fav, pixelWidth: w, pixelHeight: h, duration: 10, mediaSubtypesRawValue: 0,
                         hasAdjustments: false, originalFilename: nil, albumIdentifiers: [])
    }

    func testPhotosLevelPassesWhenPropertiesMatch() {
        let policy = MetadataPreservationPolicy(strictMode: true)
        let rows = MetadataValidator(policy: policy).comparePhotos(
            source: photos(w: 3840, h: 2160), output: photos(), expectation: expectation, profile: .default)
        XCTAssertEqual(policy.evaluate(rows), .passed)
    }

    func testPhotosLevelDetectsLostCreationDateAndLocation() {
        let policy = MetadataPreservationPolicy(strictMode: true)
        let rows = MetadataValidator(policy: policy).comparePhotos(
            source: photos(), output: photos(date: nil, lat: nil), expectation: expectation, profile: .default)
        XCTAssertEqual(rows.first { $0.field == .photosCreationDate }?.status, .missing)
        XCTAssertEqual(rows.first { $0.field == .photosLocation }?.status, .missing)
        XCTAssertEqual(policy.evaluate(rows), .failed)
    }

    func testPhotosFavoriteIsBestEffort() {
        let policy = MetadataPreservationPolicy(strictMode: true)
        let rows = MetadataValidator(policy: policy).comparePhotos(
            source: photos(fav: true), output: photos(fav: false), expectation: expectation, profile: .default)
        XCTAssertEqual(rows.first { $0.field == .photosFavorite }?.status, .mismatched)
        XCTAssertEqual(policy.evaluate(rows), .passedWithWarnings)
    }
}
