import AVFoundation
import CoreMedia
import Foundation

/// Reads the Dolby Vision RPU (HEVC NAL unit type 62) of every frame without decoding, keyed by
/// presentation time, so the per-frame metadata of two files can be compared byte for byte.
enum DolbyVisionRPU {
    struct Comparison: Codable, Sendable {
        var sourceFrames: Int
        var sourceFramesWithRPU: Int
        var outputFrames: Int
        var outputFramesWithRPU: Int
        var identicalFrames: Int          // output RPU byte-identical to the source RPU at the same time

        var identicalRatio: Double { sourceFramesWithRPU > 0 ? Double(identicalFrames) / Double(sourceFramesWithRPU) : 0 }
    }

    /// Presentation time (in 1/600 s ticks) → RPU NAL bytes, or nil for frames without one.
    static func extract(fileURL: URL) async throws -> [Int64: Data?] {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [:] }
        let desc = try await track.load(.formatDescriptions).first
        let ext = desc.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        guard let hvcC = atoms["hvcC"] as? Data, hvcC.count > 21 else { return [:] }
        let lengthSize = Int(hvcC[hvcC.startIndex + 21] & 0x03) + 1

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)   // compressed samples
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        var frames: [Int64: Data?] = [:]
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0, let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let key = Int64((pts.seconds * 600).rounded())
            frames[key] = rpu(in: data(of: block), lengthSize: lengthSize)
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        return frames
    }

    static func compare(source: [Int64: Data?], output: [Int64: Data?]) -> Comparison {
        var identical = 0
        for (t, rpu) in source {
            if let rpu, let o = output[t], o == rpu { identical += 1 }
        }
        return Comparison(sourceFrames: source.count, sourceFramesWithRPU: source.values.filter { $0 != nil }.count,
                          outputFrames: output.count, outputFramesWithRPU: output.values.filter { $0 != nil }.count,
                          identicalFrames: identical)
    }

    private static func data(of block: CMBlockBuffer) -> Data {
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        data.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        return data
    }

    /// Walks length-prefixed NAL units and returns the first UNSPEC62 (Dolby Vision RPU) unit.
    static func rpu(in sample: Data, lengthSize: Int) -> Data? {
        let bytes = [UInt8](sample)
        var i = 0
        while i + lengthSize <= bytes.count {
            var n = 0
            for k in 0..<lengthSize { n = n << 8 | Int(bytes[i + k]) }
            let start = i + lengthSize
            guard n > 1, start + n <= bytes.count else { return nil }
            let type = (bytes[start] >> 1) & 0x3F
            if type == 62 { return Data(bytes[start..<(start + n)]) }
            i = start + n
        }
        return nil
    }
}
