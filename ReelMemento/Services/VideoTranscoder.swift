import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

struct TranscodeResult: Sendable {
    var outputURL: URL
    var encodedWidth: Int
    var encodedHeight: Int
    var expectation: MetadataValidator.Expectation
    var writeDecisions: [MetadataWriteDecision]
    /// Per audio track: "passthrough" or "aac".
    var audioModes: [String]
    var targetBitrate: Int
    /// How HDR metadata was handled; nil for SDR sources.
    var hdrMetadata: HDRMetadataMode?
}

/// What happens to per-frame dynamic HDR metadata (Dolby Vision RPU) of an HLG source.
enum HDRMetadataMode: String, Codable, Sendable {
    /// The encoder analyses the new frames and writes fresh Dolby Vision metadata.
    case regenerate
    /// The decoder attaches the source's per-frame metadata and the encoder keeps it.
    case preserveOriginal
}

/// Streams a video through AVAssetReader → VTPixelTransferSession (hardware scaling) →
/// AVAssetWriter. AVAssetExportSession is not used because its presets cannot guarantee the
/// selected codec (prompt §5.3). Pixels are never rotated; the source transform is kept.
struct VideoTranscoder: Sendable {
    var metadataWriter = MetadataWriter()
    /// Default verified on iPhone 15 Pro (iOS 27): the source RPU of every frame is carried over
    /// byte for byte. Sources without Dolby Vision always use `.regenerate`.
    var hdrMetadataMode: HDRMetadataMode = .preserveOriginal
    /// Pauses the encode between frames while the device is hot; nil never pauses.
    var thermalGate: ThermalGate?

    /// - Parameter onFinalize: called when encoding is done and `finishWriting` starts writing the
    ///   movie header, which is where AVAssetWriter embeds the metadata items.
    func transcode(source: URL, output: URL, profile: CompressionProfile,
                   onFinalize: @escaping @Sendable () -> Void = {},
                   progress: @escaping @Sendable (Double) -> Void) async throws -> TranscodeResult {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ReelMementoError.unsupportedFormat(String(localized: "No video track"))
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let (natural, transform, fps, sourceRate, descs) = try await videoTrack.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions)

        let sourceExt = descs.first.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        let isHLG = (sourceExt[kCMFormatDescriptionExtension_TransferFunction as String] as? String)
            == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        if isHLG && profile.codec != .hevc {
            throw ReelMementoError.unsupportedFormat(String(localized: "H.264 can't store HDR. Choose HEVC to keep HDR."))
        }
        // HLG stays 10-bit end to end; SDR uses 8-bit.
        let pixelFormat = isHLG ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let sourceAtoms = sourceExt[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        let hasDolbyVision = ["dvcC", "dvvC", "dvwC"].contains { sourceAtoms[$0] != nil }
        let hdrMode: HDRMetadataMode? = isHLG ? (hasDolbyVision ? hdrMetadataMode : .regenerate) : nil

        let target = VideoGeometry.targetNaturalSize(natural: natural, transform: transform, preset: profile.resolution)
        let outTransform = VideoGeometry.scaledTransform(transform, from: natural, to: target)
        let display = VideoGeometry.displaySize(natural: target, transform: outTransform)
        let bitrate = Self.targetBitrate(width: Int(target.width), height: Int(target.height), fps: Double(fps),
                                         codec: profile.codec, quality: profile.quality,
                                         sourceBitrate: Double(sourceRate), hdr: isHLG)
        let estimatedBytes = StorageMonitor.estimatedOutputBytes(duration: duration.seconds, bitrate: bitrate)
        let plan = try await metadataWriter.plan(for: asset)

        // Reader
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw ReelMementoError.corruptSource(error.localizedDescription)
        }
        var readerSettings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        if hdrMode == .preserveOriginal {
            readerSettings[AVVideoDecompressionPropertiesKey] = [
                kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata as String: true,
            ]
        }
        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerSettings)
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { throw ReelMementoError.corruptSource("reader cannot add video output") }
        reader.add(videoOut)

        // Writer
        try? FileManager.default.removeItem(at: output)
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: output, fileType: .mov) } catch {
            throw ReelMementoError.exportFailed(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = false
        writer.metadata = plan.assetItems

        let videoSettings = Self.videoSettings(codec: profile.codec, size: target, bitrate: bitrate, fps: Double(fps),
                                               format: descs.first, hdrMetadata: hdrMode)
        // Never fall back silently to another codec or to SDR (prompt §5.3).
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw ReelMementoError.codecUnavailable(profile.codec)
        }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoIn.transform = outTransform
        videoIn.expectsMediaDataInRealTime = false
        videoIn.metadata = plan.videoTrackItems
        guard writer.canAdd(videoIn) else { throw ReelMementoError.codecUnavailable(profile.codec) }
        writer.add(videoIn)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: Int(target.width),
            kCVPixelBufferHeightKey as String: Int(target.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])

        // Audio: passthrough when the writer accepts the source format, otherwise AAC.
        var audioPairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        var audioModes: [String] = []
        for (index, track) in audioTracks.enumerated() {
            let fmt = try await track.load(.formatDescriptions).first
            let items = index < plan.audioTrackItems.count ? plan.audioTrackItems[index] : []
            let passOut = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let passIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
            if reader.canAdd(passOut), writer.canAdd(passIn) {
                passIn.expectsMediaDataInRealTime = false
                passIn.metadata = items
                reader.add(passOut); writer.add(passIn)
                audioPairs.append((passOut, passIn)); audioModes.append("passthrough")
                continue
            }
            guard let fmt, let aac = Self.aacSettings(for: fmt) else {
                throw ReelMementoError.unsupportedFormat(String(localized: "Audio format can't be preserved"))
            }
            let pcmOut = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let aacIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
            guard reader.canAdd(pcmOut), writer.canAdd(aacIn) else {
                throw ReelMementoError.unsupportedFormat(String(localized: "Audio format can't be preserved"))
            }
            aacIn.expectsMediaDataInRealTime = false
            aacIn.metadata = items
            reader.add(pcmOut); writer.add(aacIn)
            audioPairs.append((pcmOut, aacIn)); audioModes.append("aac")
        }

        // Timed metadata tracks (iPhone camera data): sample passthrough, linked to the new video track.
        var decisions = plan.decisions
        var metadataPairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in try await asset.loadTracks(withMediaType: .metadata) {
            let desc = try await track.load(.formatDescriptions).first
            let ids = (desc.flatMap { CMMetadataFormatDescriptionGetIdentifiers($0) as? [String] } ?? []).sorted()
            let label = ids.joined(separator: ", ")
            if let reason = MetadataWriter.timedTrackExclusionReason(identifiers: ids) {
                decisions.append(.init(scope: "timedMetadataTrack", identifier: label, disposition: .intentionallyExcluded, reason: reason))
                continue
            }
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
            input.expectsMediaDataInRealTime = false
            // Keep the source timescale; the writer's default (600) would round sample times.
            let timescale = try await track.load(.naturalTimeScale)
            if timescale > 0 { input.mediaTimeScale = timescale }
            guard reader.canAdd(out), writer.canAdd(input) else {
                decisions.append(.init(scope: "timedMetadataTrack", identifier: label, disposition: .rejectedByWriter,
                                       reason: "The writer does not accept this metadata format."))
                continue
            }
            reader.add(out)
            writer.add(input)
            let describesVideo = try await track.loadAssociatedTracks(ofType: .metadataReferent).contains { $0.mediaType == .video }
            let association = AVAssetTrack.AssociationType.metadataReferent.rawValue
            if describesVideo, input.canAddTrackAssociation(withTrackOf: videoIn, type: association) {
                input.addTrackAssociation(withTrackOf: videoIn, type: association)
            }
            metadataPairs.append((out, input))
            decisions.append(.init(scope: "timedMetadataTrack", identifier: label, disposition: .written, reason: nil))
        }

        let scaler = try PixelScaler(needsScaling: target != natural)

        let writeGuard = StorageMonitor.WriteGuard()
        guard reader.startReading() else {
            throw ReelMementoError.corruptSource(reader.error?.localizedDescription ?? "startReading failed")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            if let full = Self.spaceError(writer.error, guard: writeGuard, output: output, estimatedBytes: estimatedBytes) { throw full }
            throw ReelMementoError.exportFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let session = TranscodeSession(reader: reader, writer: writer)
        let totalSeconds = max(duration.seconds, 0.001)

        let thermalGate = self.thermalGate
        let videoPump = SamplePump(output: videoOut, input: videoIn, label: "video", session: session) { sample in
            guard let src = CMSampleBufferGetImageBuffer(sample) else { return true } // non-image marker buffers
            thermalGate?.blockUntilCool(isCancelled: { session.isCancelled })
            guard !session.isCancelled else { return false }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard writeGuard.hasRoom(fraction: pts.isNumeric ? min(1, pts.seconds / totalSeconds) : 0) else { return false }
            let buffer: CVPixelBuffer
            if scaler.needsScaling {
                guard let pool = adaptor.pixelBufferPool, let dst = scaler.scale(src, pool: pool) else { return false }
                buffer = dst
            } else {
                buffer = src
            }
            guard adaptor.append(buffer, withPresentationTime: pts) else { return false }
            if pts.isNumeric { progress(min(1, pts.seconds / totalSeconds)) }
            return true
        }
        let audioPumps = audioPairs.enumerated().map { i, pair in
            SamplePump(output: pair.0, input: pair.1, label: "audio\(i)", session: session) { sample in
                pair.1.append(sample)
            }
        }
        let metadataPumps = metadataPairs.enumerated().map { i, pair in
            SamplePump(output: pair.0, input: pair.1, label: "metadata\(i)", session: session) { sample in
                pair.1.append(sample)
            }
        }

        let succeeded = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                for pump in [videoPump] + audioPumps + metadataPumps {
                    group.addTask { await pump.run() }
                }
                var all = true
                for await ok in group { all = all && ok }
                return all
            }
        } onCancel: {
            session.cancel()
        }

        if session.isCancelled || Task.isCancelled {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw CancellationError()
        }
        guard succeeded, reader.status == .completed else {
            let readerError = reader.error?.localizedDescription
            let writerError = writer.error?.localizedDescription
            let full = Self.spaceError(writer.error, guard: writeGuard, output: output, estimatedBytes: estimatedBytes)
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            if let full { throw full }
            if let readerError { throw ReelMementoError.corruptSource(readerError) }
            throw ReelMementoError.exportFailed(writerError ?? "append failed")
        }
        // End exactly where the original ends so the movie duration matches the source.
        writer.endSession(atSourceTime: duration)
        onFinalize()
        await writer.finishWriting()
        guard writer.status == .completed else {
            let full = Self.spaceError(writer.error, guard: writeGuard, output: output, estimatedBytes: estimatedBytes)
            try? FileManager.default.removeItem(at: output)
            if let full { throw full }
            throw ReelMementoError.exportFailed(writer.error?.localizedDescription ?? "finishWriting status \(writer.status.rawValue)")
        }
        progress(1)

        return TranscodeResult(
            outputURL: output,
            encodedWidth: Int(target.width), encodedHeight: Int(target.height),
            expectation: .init(displayWidth: Int(display.width), displayHeight: Int(display.height), codec: profile.codec,
                              hdrMetadata: hdrMode),
            writeDecisions: decisions,
            audioModes: audioModes,
            targetBitrate: bitrate,
            hdrMetadata: hdrMode
        )
    }

    /// Running out of space (the guard stopped the write, or the disk is full) is reported as a storage
    /// problem the user can act on, not as a failed compression. Call before the partial output is removed.
    private static func spaceError(_ error: Error?, guard writeGuard: StorageMonitor.WriteGuard, output: URL,
                                   estimatedBytes: Int64) -> ReelMementoError? {
        let trippedFree = writeGuard.trippedFree
        guard trippedFree != nil || error.map(StorageMonitor.isOutOfSpace) == true else { return nil }
        let required = StorageMonitor.spaceNeeded(written: FileManager.default.fileSize(at: output) ?? 0,
                                                  estimated: estimatedBytes, fraction: writeGuard.progress)
        return .insufficientStorage(required: required, available: trippedFree ?? StorageMonitor().freeBytes() ?? 0)
    }

    // MARK: - Settings

    /// Bits-per-pixel heuristic (HEVC ≈ 0.10, H.264 ≈ 0.16 bpp at 30 fps; frame rates above 30 add
    /// half their extra cost). Capped at 90 % of the source bitrate so a re-encode never inflates
    /// the stream; whether the *file* got smaller is still checked from real sizes afterwards.
    /// 10-bit HDR gets 25 % more bits so highlight gradients don't band.
    static func targetBitrate(width: Int, height: Int, fps: Double, codec: OutputCodec, quality: QualityLevel,
                              sourceBitrate: Double, hdr: Bool = false) -> Int {
        let bpp = (codec == .hevc ? 0.10 : 0.16) * (hdr ? 1.25 : 1) * quality.bitrateMultiplier
        let f = fps > 0 ? fps : 30
        let effectiveFPS = f <= 30 ? f : 30 + (f - 30) * 0.5
        var rate = Double(width * height) * effectiveFPS * bpp
        if sourceBitrate > 0 { rate = min(rate, sourceBitrate * 0.9) }
        return max(Int(rate), 500_000)
    }

    static func videoSettings(codec: OutputCodec, size: CGSize, bitrate: Int, fps: Double,
                              format: CMFormatDescription?, hdrMetadata: HDRMetadataMode? = nil) -> [String: Any] {
        let hdr = hdrMetadata != nil
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps > 0 ? fps : 30,
            AVVideoProfileLevelKey: codec == .hevc
                ? (hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String
                : AVVideoProfileLevelH264HighAutoLevel,
        ]
        if let hdrMetadata {
            // Auto: VideoToolbox inserts Dolby Vision metadata for HLG output where the device supports it.
            compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_Auto as String
            compression[kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String] = hdrMetadata == .preserveOriginal
        }
        if codec == .h264 { compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC }
        var settings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: compression,
        ]
        // Carry the source color tags over only when all three are recorded; never invent them.
        if let format, let ext = CMFormatDescriptionGetExtensions(format) as? [String: Any],
           let p = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
           let t = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
           let m = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t, AVVideoYCbCrMatrixKey: m,
            ]
        }
        return settings
    }

    static func aacSettings(for format: CMFormatDescription) -> [String: Any]? {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        let channels = Int(asbd.mChannelsPerFrame)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: channels,
            AVSampleRateKey: asbd.mSampleRate,
            AVEncoderBitRateKey: min(64_000 * max(channels, 1), 320_000),
        ]
        if channels > 2 {
            var size = 0
            guard let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size), size > 0 else { return nil }
            settings[AVChannelLayoutKey] = Data(bytes: layout, count: size)
        }
        return settings
    }
}

// MARK: - Helpers

/// Hardware scaling via VideoToolbox. Used only from the video pump's serial queue.
private final class PixelScaler: @unchecked Sendable {
    let needsScaling: Bool
    private var session: VTPixelTransferSession?

    init(needsScaling: Bool) throws {
        self.needsScaling = needsScaling
        guard needsScaling else { return }
        var s: VTPixelTransferSession?
        let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s)
        guard status == noErr, let s else { throw ReelMementoError.exportFailed("VTPixelTransferSessionCreate \(status)") }
        VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        session = s
    }

    func scale(_ src: CVPixelBuffer, pool: CVPixelBufferPool) -> CVPixelBuffer? {
        guard let session else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        guard VTPixelTransferSessionTransferImage(session, from: src, to: dst) == noErr else { return nil }
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    deinit {
        if let session { VTPixelTransferSessionInvalidate(session) }
    }
}

/// Shared cancellation state for one transcode. Reader/writer are only touched for cancellation.
private final class TranscodeSession: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let reader: AVAssetReader
    private let writer: AVAssetWriter

    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock { cancelled = true }
        reader.cancelReading()
    }
}

/// Moves samples from one reader output to one writer input on its own serial queue.
/// `@unchecked Sendable` is justified: all mutable state is confined to `queue`.
private final class SamplePump: @unchecked Sendable {
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput
    private let queue: DispatchQueue
    private let session: TranscodeSession
    private let append: (CMSampleBuffer) -> Bool
    private var finished = false

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, label: String,
         session: TranscodeSession, append: @escaping (CMSampleBuffer) -> Bool) {
        self.output = output
        self.input = input
        self.queue = DispatchQueue(label: "com.reelmemento.pump.\(label)", qos: .userInitiated)
        self.session = session
        self.append = append
    }

    /// Returns true when all samples were appended and the input was marked finished.
    func run() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !finished else { return }
                while input.isReadyForMoreMediaData {
                    if session.isCancelled {
                        finish(false, continuation)
                        return
                    }
                    guard let sample = output.copyNextSampleBuffer() else {
                        finish(true, continuation)
                        return
                    }
                    if !append(sample) {
                        finish(false, continuation)
                        return
                    }
                }
            }
        }
    }

    private func finish(_ ok: Bool, _ continuation: CheckedContinuation<Bool, Never>) {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        continuation.resume(returning: ok)
    }
}
