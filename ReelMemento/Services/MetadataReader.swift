import CryptoKit
import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

/// Reads media-file metadata (domain B) into a `MetadataSnapshot`.
/// Reads every available metadata format, not only `commonMetadata`, plus per-track metadata.
struct MetadataReader: Sendable {

    func read(fileURL: URL, sourceAssetIdentifier: String? = nil, photos: PhotosProperties? = nil) async throws -> MetadataSnapshot {
        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var snapshot = try await read(asset: asset, sourceAssetIdentifier: sourceAssetIdentifier, photos: photos)
        snapshot.filename = photos?.originalFilename ?? fileURL.lastPathComponent
        snapshot.containerType = UTType(filenameExtension: fileURL.pathExtension)?.identifier
        if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            snapshot.fileSize = Int64(size)
        }
        return snapshot
    }

    func read(asset: AVAsset, sourceAssetIdentifier: String? = nil, photos: PhotosProperties? = nil) async throws -> MetadataSnapshot {
        let (duration, formats) = try await asset.load(.duration, .availableMetadataFormats)
        var assetItems: [AVMetadataItem] = []
        for format in formats {
            assetItems += try await asset.loadMetadata(for: format)
        }
        var rawItems = await Self.rawItems(assetItems, scope: "asset")

        var video: VideoTrackInfo?
        var videoCount = 0, timedCount = 0, otherCount = 0
        var audio: [AudioTrackInfo] = []
        var timedTracks: [TimedMetadataTrackInfo] = []

        for track in try await asset.load(.tracks) {
            switch track.mediaType {
            case .video:
                videoCount += 1
                if video == nil { video = try await Self.videoInfo(track) }
                rawItems += await Self.rawItems(try await Self.trackMetadata(track), scope: "videoTrack")
            case .audio:
                audio.append(try await Self.audioInfo(track))
                rawItems += await Self.rawItems(try await Self.trackMetadata(track), scope: "audioTrack")
            case .metadata:
                timedCount += 1
                timedTracks.append(try await Self.timedMetadataInfo(track, asset: asset))
            default:
                otherCount += 1
            }
        }

        let capture = await Self.captureFields(assetItems)
        return MetadataSnapshot(
            capturedAt: Date(),
            sourceAssetIdentifier: sourceAssetIdentifier,
            filename: nil, containerType: nil, fileSize: nil,
            captureDate: capture.date, captureDateRaw: capture.dateRaw,
            captureUTCOffsetSeconds: capture.offset,
            location: capture.location, locationRaw: capture.locationRaw,
            make: capture.make, model: capture.model, software: capture.software,
            durationSeconds: duration.seconds.isFinite ? duration.seconds : 0,
            video: video, videoTrackCount: videoCount, audioTracks: audio,
            timedMetadataTrackCount: timedCount, otherTrackCount: otherCount,
            metadataItems: rawItems, photos: photos,
            timedMetadataTracks: timedTracks
        )
    }

    // MARK: - Tracks

    private static func trackMetadata(_ track: AVAssetTrack) async throws -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        for format in try await track.load(.availableMetadataFormats) {
            items += try await track.loadMetadata(for: format)
        }
        return items
    }

    static func videoInfo(_ track: AVAssetTrack) async throws -> VideoTrackInfo {
        let (natural, transform, fps, minFrame, rate, descs) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .estimatedDataRate, .formatDescriptions)
        let display = VideoGeometry.displaySize(natural: natural, transform: transform)
        let desc = descs.first
        let codec = desc.map { FourCC.string(CMFormatDescriptionGetMediaSubType($0)) } ?? "unknown"
        let ext = desc.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let matrix = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        let isDolbyVision = ["dvh1", "dvhe", "dva1", "dvav"].contains(codec)
            || atoms.keys.contains { ["dvcC", "dvvC", "dvwC"].contains($0) }
        let hdrTransfers: Set<String> = [
            kCVImageBufferTransferFunction_ITU_R_2100_HLG as String,
            kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String,
        ]
        let isHDR = isDolbyVision || transfer.map(hdrTransfers.contains) == true
        let dvRecord = (atoms["dvcC"] ?? atoms["dvvC"] ?? atoms["dvwC"]) as? Data
        let t = AffineTransformValue(transform)
        return VideoTrackInfo(
            codec: codec,
            naturalWidth: Int(natural.width), naturalHeight: Int(natural.height),
            displayWidth: Int(display.width), displayHeight: Int(display.height),
            rotationDegrees: MetadataNormalizer.rotationDegrees(t), transform: t,
            nominalFrameRate: Double(fps),
            minFrameDurationSeconds: minFrame.isValid && minFrame.seconds > 0 ? minFrame.seconds : nil,
            estimatedDataRate: Double(rate),
            colorPrimaries: primaries, transferFunction: transfer, yCbCrMatrix: matrix,
            isHDR: isHDR, isDolbyVision: isDolbyVision,
            bitDepth: bitDepth(ext: ext, atoms: atoms),
            dolbyVision: dvRecord.flatMap(DolbyVisionConfig.init(record:))
        )
    }

    /// Bit depth from the format extension, else from the HEVC configuration record
    /// (`bitDepthLumaMinus8` at byte 17 of `hvcC`). H.264 without the extension is 8-bit.
    static func bitDepth(ext: [String: Any], atoms: [String: Any]) -> Int? {
        if let n = ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int { return n }
        if let hvcC = atoms["hvcC"] as? Data, hvcC.count > 17 {
            return Int(hvcC[hvcC.startIndex + 17] & 0x07) + 8
        }
        if atoms["avcC"] != nil { return 8 }
        return nil
    }

    /// Identifiers come from the format description; the digest is computed over all samples
    /// (passthrough read, no decoding).
    static func timedMetadataInfo(_ track: AVAssetTrack, asset: AVAsset) async throws -> TimedMetadataTrackInfo {
        let desc = try await track.load(.formatDescriptions).first
        let subtype = desc.map { FourCC.string(CMFormatDescriptionGetMediaSubType($0)) } ?? "unknown"
        let identifiers = (desc.flatMap { CMMetadataFormatDescriptionGetIdentifiers($0) as? [String] } ?? []).sorted()
        let describes = try await track.loadAssociatedTracks(ofType: .metadataReferent)
        let describesVideo = describes.contains { $0.mediaType == .video }
        // Timing is compared as presented: a sample running past the track's edit is cut there,
        // whether the file stores that cut in an edit list or in the sample duration.
        let presentedEnd = try await track.load(.timeRange).end

        var hasher = SHA256()
        var payloadHasher = SHA256()
        var count = 0, bytes = 0
        var first: Double?, end: Double?
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        if reader.startReading() {
            // Marker buffers (no samples: empty edits, end-of-data) are container bookkeeping that
            // writers add on their own; only real samples are compared.
            while let sample = output.copyNextSampleBuffer() {
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                count += 1
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                var dur = CMSampleBufferGetDuration(sample)
                if pts.isNumeric, dur.isNumeric, presentedEnd.isNumeric, CMTimeAdd(pts, dur) > presentedEnd {
                    dur = CMTimeMaximum(.zero, CMTimeSubtract(presentedEnd, pts))
                }
                let timing = [pts, dur].map { $0.isNumeric ? Int64(($0.seconds * 1_000_000).rounded()) : -1 }
                timing.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                if pts.isNumeric {
                    first = min(first ?? pts.seconds, pts.seconds)
                    end = max(end ?? 0, pts.seconds + (dur.isNumeric ? dur.seconds : 0))
                }
                if let block = CMSampleBufferGetDataBuffer(sample) {
                    let length = CMBlockBufferGetDataLength(block)
                    var data = Data(count: length)
                    data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                    hasher.update(data: data)
                    payloadHasher.update(data: data)
                    bytes += length
                }
            }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return TimedMetadataTrackInfo(formatSubtype: subtype, identifiers: identifiers, sampleCount: count,
                                      payloadBytes: bytes, digest: reader.status == .failed ? "unreadable" : digest,
                                      payloadDigest: payloadHasher.finalize().map { String(format: "%02x", $0) }.joined(),
                                      firstTime: first, endTime: end, describesVideo: describesVideo)
    }

    static func audioInfo(_ track: AVAssetTrack) async throws -> AudioTrackInfo {
        let descs = try await track.load(.formatDescriptions)
        guard let desc = descs.first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else {
            return AudioTrackInfo(formatID: "unknown", channelCount: 0, sampleRate: 0)
        }
        return AudioTrackInfo(formatID: FourCC.string(asbd.mFormatID),
                              channelCount: Int(asbd.mChannelsPerFrame), sampleRate: asbd.mSampleRate)
    }

    // MARK: - Metadata items

    static func rawItems(_ items: [AVMetadataItem], scope: String) async -> [RawMetadataItem] {
        var result: [RawMetadataItem] = []
        for item in items {
            let (string, number, date, data) = ((try? await item.load(.stringValue)) ?? nil,
                                                (try? await item.load(.numberValue)) ?? nil,
                                                (try? await item.load(.dateValue)) ?? nil,
                                                (try? await item.load(.dataValue)) ?? nil)
            result.append(RawMetadataItem(
                scope: scope,
                keySpace: item.keySpace?.rawValue,
                identifier: item.identifier?.rawValue,
                dataType: item.dataType,
                extendedLanguageTag: item.extendedLanguageTag,
                locale: item.locale?.identifier,
                stringValue: string,
                numberValue: number?.doubleValue,
                dateValue: date,
                dataLength: string == nil && number == nil ? data?.count : nil
            ))
        }
        return result
    }

    struct CaptureFields: Sendable {
        var date: Date?
        var dateRaw: String?
        var offset: Int?
        var location: GeoLocation?
        var locationRaw: String?
        var make: String?
        var model: String?
        var software: String?
    }

    /// Identifier priority: QuickTime metadata (mdta) → QuickTime user data (udta) → common keys.
    /// The movie header (mvhd) creation time is intentionally ignored: writers stamp it with the
    /// export time, so it is not capture information.
    static func captureFields(_ items: [AVMetadataItem]) async -> CaptureFields {
        func firstString(_ ids: [AVMetadataIdentifier]) async -> String? {
            for id in ids {
                for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id) {
                    if let s = MetadataNormalizer.normalizeString(try? await item.load(.stringValue)) { return s }
                }
            }
            return nil
        }
        var fields = CaptureFields()
        if let raw = await firstString([.quickTimeMetadataCreationDate, .quickTimeUserDataCreationDate, .commonIdentifierCreationDate]) {
            fields.dateRaw = raw
            if let parsed = MetadataNormalizer.parseCaptureDate(raw) {
                fields.date = parsed.date
                fields.offset = parsed.utcOffsetSeconds
            }
        }
        if let iso = await firstString([.quickTimeMetadataLocationISO6709, .quickTimeUserDataLocationISO6709, .commonIdentifierLocation]) {
            fields.locationRaw = iso
            fields.location = MetadataNormalizer.parseISO6709(iso)
        }
        fields.make = await firstString([.quickTimeMetadataMake, .quickTimeUserDataMake, .commonIdentifierMake])
        fields.model = await firstString([.quickTimeMetadataModel, .quickTimeUserDataModel, .commonIdentifierModel])
        fields.software = await firstString([.quickTimeMetadataSoftware, .quickTimeUserDataSoftware, .commonIdentifierSoftware])
        return fields
    }
}
