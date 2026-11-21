import AVFoundation
import CoreVideo
import Foundation

/// Compares picture brightness of the original and the output at the same moments. Frames are
/// decoded to 10-bit luma without tone mapping, so HLG code values are compared directly (both
/// files share the same transfer function — the dynamic-range row enforces that).
struct LuminanceProbe: Sendable {
    struct Stats: Codable, Hashable, Sendable {
        var mean: Double     // normalized 0…1 (video range)
        var p99: Double      // 99th percentile, approximates highlight level
    }

    /// Normalized luma differences allowed between source and output.
    static let meanTolerance = 0.02
    static let highlightTolerance = 0.03
    static let sampleFractions = [0.1, 0.5, 0.9]

    func compare(source: URL, output: URL, level: VerificationLevel, policy: MetadataPreservationPolicy) async -> MetadataComparisonResult {
        func row(_ status: ComparisonStatus, _ o: String?, _ c: String?, _ detail: String) -> MetadataComparisonResult {
            .init(level: level, field: .luminance, key: nil, required: policy.isRequired(.luminance),
                  status: status, original: o, converted: c, detail: detail)
        }
        do {
            let s = try await stats(fileURL: source)
            let o = try await stats(fileURL: output)
            guard s.count == o.count, !s.isEmpty else { return row(.unverifiable, nil, nil, "Frames could not be sampled.") }
            let dMean = zip(s, o).map { abs($0.mean - $1.mean) }.max() ?? 0
            let dHigh = zip(s, o).map { abs($0.p99 - $1.p99) }.max() ?? 0
            let ok = dMean <= Self.meanTolerance && dHigh <= Self.highlightTolerance
            return row(ok ? .preserved : .mismatched, Self.describe(s), Self.describe(o),
                       String(format: "Max Δ mean %.3f (≤ %.2f), max Δ highlights %.3f (≤ %.2f) at 10/50/90 %% of the video.",
                              dMean, Self.meanTolerance, dHigh, Self.highlightTolerance))
        } catch {
            return row(.unverifiable, nil, nil, "Frames could not be sampled: \(error.localizedDescription)")
        }
    }

    static func describe(_ stats: [Stats]) -> String {
        stats.map { String(format: "%.3f/%.3f", $0.mean, $0.p99) }.joined(separator: " · ")
    }

    func stats(fileURL: URL) async throws -> [Stats] {
        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        var result: [Stats] = []
        for f in Self.sampleFractions {
            let start = CMTimeMultiplyByFloat64(duration, multiplier: f)
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: start, duration: CMTime(seconds: 1, preferredTimescale: 600))
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            ])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
            var pixel: CVPixelBuffer?
            while pixel == nil, let sample = out.copyNextSampleBuffer() {
                pixel = CMSampleBufferGetImageBuffer(sample)
            }
            reader.cancelReading()
            guard let pixel else { throw CocoaError(.fileReadCorruptFile) }
            result.append(Self.lumaStats(pixel))
        }
        return result
    }

    /// x420 stores each 10-bit sample in the high bits of a 16-bit word. Every 4th pixel is sampled.
    static func lumaStats(_ buffer: CVPixelBuffer) -> Stats {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return Stats(mean: 0, p99: 0) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var histogram = [Int](repeating: 0, count: 1024)
        var sum = 0, count = 0
        for y in Swift.stride(from: 0, to: height, by: 4) {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
            for x in Swift.stride(from: 0, to: width, by: 4) {
                let v = Int(row[x] >> 6)
                histogram[v] += 1
                sum += v
                count += 1
            }
        }
        guard count > 0 else { return Stats(mean: 0, p99: 0) }
        let threshold = Int(Double(count) * 0.99)
        var cumulative = 0, p99 = 0
        for (v, n) in histogram.enumerated() {
            cumulative += n
            if cumulative >= threshold { p99 = v; break }
        }
        func normalize(_ v: Double) -> Double { min(max((v - 64) / 876, 0), 1) }   // 10-bit video range
        return Stats(mean: normalize(Double(sum) / Double(count)), p99: normalize(Double(p99)))
    }
}
