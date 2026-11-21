import AVFoundation
import Foundation

/// Proves the output is decodable by rendering real frames, with the track transform applied.
/// The rendered frame size also independently confirms the display orientation.
struct PlaybackVerifier: Sendable {

    func verify(fileURL: URL, expectation: MetadataValidator.Expectation, level: VerificationLevel,
                policy: MetadataPreservationPolicy) async -> MetadataComparisonResult {
        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let expected = "\(expectation.displayWidth)×\(expectation.displayHeight)"
        func row(_ status: ComparisonStatus, _ converted: String?, _ detail: String?) -> MetadataComparisonResult {
            .init(level: level, field: .playback, key: nil, required: policy.isRequired(.playback),
                  status: status, original: expected, converted: converted, detail: detail)
        }
        do {
            let duration = try await asset.load(.duration)
            var sizes: [String] = []
            for t in [CMTime.zero, CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2)] {
                let (image, _) = try await generator.image(at: t)
                sizes.append("\(image.width)×\(image.height)")
            }
            let ok = sizes.allSatisfy { $0 == expected }
            return row(ok ? .preserved : .mismatched, sizes.joined(separator: ", "),
                       ok ? "Decoded frames at start and middle." : "Decoded frame size differs from the expected display size.")
        } catch {
            return row(.missing, nil, "Frames could not be decoded: \(error.localizedDescription)")
        }
    }
}
