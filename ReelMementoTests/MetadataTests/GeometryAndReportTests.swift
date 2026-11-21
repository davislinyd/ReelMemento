import CoreGraphics
import XCTest
@testable import ReelMemento

final class VideoGeometryTests: XCTestCase {
    private let portrait = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 2160, ty: 0)

    func testLandscape4KTo1080p() {
        let s = VideoGeometry.targetNaturalSize(natural: CGSize(width: 3840, height: 2160), transform: .identity, preset: .p1080)
        XCTAssertEqual(s, CGSize(width: 1920, height: 1080))
    }

    func testPortrait4KTo1080pUsesDisplaySize() {
        let natural = CGSize(width: 3840, height: 2160)
        XCTAssertEqual(VideoGeometry.displaySize(natural: natural, transform: portrait), CGSize(width: 2160, height: 3840))
        let target = VideoGeometry.targetNaturalSize(natural: natural, transform: portrait, preset: .p1080)
        XCTAssertEqual(target, CGSize(width: 1920, height: 1080))
        let t = VideoGeometry.scaledTransform(portrait, from: natural, to: target)
        XCTAssertEqual(t.tx, 1080, accuracy: 0.001, "translation follows the scaled height")
        XCTAssertEqual(VideoGeometry.displaySize(natural: target, transform: t), CGSize(width: 1080, height: 1920))
        // The transformed frame must land at the origin (not displaced off-screen).
        let rect = CGRect(origin: .zero, size: target).applying(t)
        XCTAssertEqual(rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 0, accuracy: 0.001)
    }

    func testNoUpscale() {
        let s = VideoGeometry.targetNaturalSize(natural: CGSize(width: 1280, height: 720), transform: .identity, preset: .p1080)
        XCTAssertEqual(s, CGSize(width: 1280, height: 720))
    }

    func testOriginalPresetKeepsSize() {
        let s = VideoGeometry.targetNaturalSize(natural: CGSize(width: 3840, height: 2160), transform: .identity, preset: .original)
        XCTAssertEqual(s, CGSize(width: 3840, height: 2160))
    }

    func testOddAspectStaysEvenWithoutStretching() {
        // 1440×1080 (4:3) to 720p → 960×720.
        let s = VideoGeometry.targetNaturalSize(natural: CGSize(width: 1440, height: 1080), transform: .identity, preset: .p720)
        XCTAssertEqual(s, CGSize(width: 960, height: 720))
        let s2 = VideoGeometry.targetNaturalSize(natural: CGSize(width: 1918, height: 1078), transform: .identity, preset: .p720)
        XCTAssertEqual(Int(s2.width) % 2, 0)
        XCTAssertEqual(Int(s2.height) % 2, 0)
        XCTAssertEqual(s2.width / s2.height, 1918.0 / 1078.0, accuracy: 0.01)
    }

    func testBitrateNeverExceedsSource() {
        let r = VideoTranscoder.targetBitrate(width: 1920, height: 1080, fps: 30, codec: .hevc, quality: .standard, sourceBitrate: 2_000_000)
        XCTAssertLessThanOrEqual(r, 1_800_000)
        let high = VideoTranscoder.targetBitrate(width: 1920, height: 1080, fps: 30, codec: .hevc, quality: .high, sourceBitrate: 2_000_000)
        XCTAssertLessThanOrEqual(high, 1_800_000)
    }

    func testQualityLevelScalesBitrate() {
        func rate(_ q: QualityLevel) -> Double {
            Double(VideoTranscoder.targetBitrate(width: 1920, height: 1080, fps: 30, codec: .hevc, quality: q, sourceBitrate: 0))
        }
        XCTAssertEqual(rate(.standard), 6_220_800, accuracy: 1)   // 1920 × 1080 × 30 × 0.10 bpp
        XCTAssertEqual(rate(.high), 8_709_120, accuracy: 1)
        XCTAssertEqual(rate(.compact), 4_354_560, accuracy: 1)
    }

    func testAdditionalResolutionPresets() {
        let uhd = CGSize(width: 3840, height: 2160)
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: uhd, transform: .identity, preset: .p2160), uhd)
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: uhd, transform: .identity, preset: .p1440), CGSize(width: 2560, height: 1440))
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: uhd, transform: .identity, preset: .p540), CGSize(width: 960, height: 540))
        // Portrait 4K (stored landscape, rotated 90°) keeps the natural orientation.
        let portrait = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 2160, ty: 0)
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: uhd, transform: portrait, preset: .p540), CGSize(width: 960, height: 540))
        // 1080p is never upscaled by the larger presets.
        let fhd = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: fhd, transform: .identity, preset: .p1440), fhd)
        XCTAssertEqual(VideoGeometry.targetNaturalSize(natural: fhd, transform: .identity, preset: .p2160), fhd)
    }
}

final class ReportTests: XCTestCase {

    private func report(original: Int64?, output: Int64?) -> MetadataVerificationReport {
        let snap = MetadataSnapshot(
            capturedAt: Date(timeIntervalSince1970: 0), sourceAssetIdentifier: "A", filename: "IMG.MOV", containerType: nil,
            fileSize: original, captureDate: nil, captureDateRaw: nil, captureUTCOffsetSeconds: nil,
            location: GeoLocation(latitude: 25.0330, longitude: 121.5654, altitude: 10, rawISO6709: "+25.0330+121.5654+010.000/"),
            locationRaw: "+25.0330+121.5654+010.000/", make: nil, model: nil, software: nil, durationSeconds: 1,
            video: nil, videoTrackCount: 0, audioTracks: [], timedMetadataTrackCount: 0, otherTrackCount: 0,
            metadataItems: [RawMetadataItem(scope: "asset", keySpace: "mdta", identifier: "mdta/com.apple.quicktime.location.ISO6709",
                                            dataType: nil, extendedLanguageTag: nil, locale: nil,
                                            stringValue: "+25.0330+121.5654+010.000/", numberValue: nil, dateValue: nil, dataLength: nil)],
            photos: nil)
        return MetadataVerificationReport(
            jobID: UUID(), createdAt: Date(timeIntervalSince1970: 0), profile: .default, source: snap, output: snap,
            results: [MetadataComparisonResult(level: .file, field: .location, key: nil, required: true, status: .preserved,
                                               original: "+25.0330+121.5654+010.000/", converted: "+25.0330+121.5654+010.000/", detail: nil)],
            writeDecisions: [], outcome: .passed, originalFileSize: original, outputFileSize: output)
    }

    func testSavingsOnlyWhenSmaller() {
        XCTAssertEqual(report(original: 1000, output: 250).bytesSaved, 750)
        XCTAssertEqual(try XCTUnwrap(report(original: 1000, output: 250).compressionRatio), 0.25, accuracy: 1e-9)
        XCTAssertNil(report(original: 1000, output: 1200).bytesSaved, "larger output must not claim savings")
        XCTAssertNil(report(original: nil, output: 1200).bytesSaved)
    }

    func testSanitizedJSONContainsNoCoordinates() throws {
        let data = try report(original: 1000, output: 250).exportJSON(sanitize: true)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("25.033"), json)
        XCTAssertFalse(json.contains("121.5654"))
        XCTAssertTrue(json.contains("<redacted>"))
        XCTAssertTrue(json.contains("\"status\" : \"preserved\""))
    }

    func testUnsanitizedJSONRoundTrips() throws {
        let data = try report(original: 1000, output: 250).exportJSON(sanitize: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MetadataVerificationReport.self, from: data)
        XCTAssertEqual(decoded.source.location?.latitude, 25.0330)
        XCTAssertEqual(decoded.results.first?.status, .preserved)
    }
}
