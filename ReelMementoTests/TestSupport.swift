import Foundation
import XCTest

/// Fixtures are SYNTHETIC videos produced by `Scripts/make_fixtures.sh` (ffmpeg test patterns,
/// sine tone, fictitious metadata). No personal media is ever used in tests.
enum Fixture: String, CaseIterable {
    case landscape4KHEVC = "RM_4K_Landscape_HEVC_30fps"
    case portrait4KH264 = "RM_4K_Portrait_H264_60fps"
    case noGPS1080H264 = "RM_1080p_NoGPS_H264_30fps"
    case noAudio1080HEVC = "RM_1080p_NoAudio_HEVC_30fps"
    case hdrHLG4K = "RM_4K_HDR_HLG_HEVC_30fps"

    func url(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let bundle = Bundle(for: BundleToken.self)
        guard let url = bundle.url(forResource: rawValue, withExtension: "mov", subdirectory: "Fixtures") else {
            XCTFail("Missing fixture \(rawValue).mov — run Scripts/make_fixtures.sh before testing.", file: file, line: line)
            throw XCTSkip("fixture missing")
        }
        return url
    }
}

private final class BundleToken {}

func makeTemporaryDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RMTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
