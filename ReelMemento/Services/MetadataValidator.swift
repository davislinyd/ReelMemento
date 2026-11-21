import AVFoundation
import Foundation

/// Compares snapshots and produces classified, independently checked results.
/// It never trusts writer return values: every row is derived from values re-read from the output.
struct MetadataValidator: Sendable {
    var policy: MetadataPreservationPolicy
    var tolerances: MetadataTolerances = .standard

    /// What the output is supposed to look like (from the user's selection + geometry).
    struct Expectation: Codable, Hashable, Sendable {
        var displayWidth: Int
        var displayHeight: Int
        var codec: OutputCodec
        /// Set for HLG sources: how Dolby Vision metadata was handled by the transcoder.
        var hdrMetadata: HDRMetadataMode? = nil
    }

    /// Identifiers already covered by dedicated rows; excluded from the "additional metadata" rows.
    static let primaryIdentifiers: Set<String> = Set([
        AVMetadataIdentifier.quickTimeMetadataCreationDate, .quickTimeMetadataLocationISO6709,
        .quickTimeMetadataMake, .quickTimeMetadataModel, .quickTimeMetadataSoftware,
        .quickTimeUserDataCreationDate, .quickTimeUserDataLocationISO6709,
        .quickTimeUserDataMake, .quickTimeUserDataModel, .quickTimeUserDataSoftware,
    ].map(\.rawValue))

    // MARK: - Level 1: file → file

    func compareFiles(source: MetadataSnapshot,
                      output: MetadataSnapshot,
                      expectation: Expectation,
                      decisions: [MetadataWriteDecision],
                      level: VerificationLevel = .file,
                      rpu: DolbyVisionRPU.Comparison? = nil) -> [MetadataComparisonResult] {
        var rows: [MetadataComparisonResult] = []
        func add(_ field: MetadataField, _ status: ComparisonStatus, _ original: String?, _ converted: String?,
                 _ detail: String? = nil, key: String? = nil) {
            rows.append(.init(level: level, field: field, key: key, required: policy.isRequired(field),
                              status: status, original: original, converted: converted, detail: detail))
        }

        // Capture date (absolute instant), then the recorded UTC offset as a separate fact.
        let dateRow = compareCaptureDate(source, output)
        add(.captureDate, dateRow.0, source.captureDateRaw, output.captureDateRaw, dateRow.1)

        if let srcOffset = source.captureUTCOffsetSeconds {
            let s = MetadataNormalizer.formatUTCOffset(srcOffset)
            if let outOffset = output.captureUTCOffsetSeconds {
                add(.captureUTCOffset, outOffset == srcOffset ? .preserved : .mismatched, s, MetadataNormalizer.formatUTCOffset(outOffset))
            } else {
                add(.captureUTCOffset, .missing, s, nil)
            }
        } else {
            add(.captureUTCOffset, .notPresentInSource, nil, output.captureUTCOffsetSeconds.map(MetadataNormalizer.formatUTCOffset),
                source.captureDateRaw != nil ? "The source date string records no UTC offset; none is invented." : nil)
        }

        // Location + altitude.
        let loc = compareLocation(src: source.location, srcRaw: source.locationRaw, out: output.location, outRaw: output.locationRaw)
        add(.location, loc.0, source.locationRaw, output.locationRaw, loc.1)
        if let srcAlt = source.location?.altitude {
            if let outAlt = output.location?.altitude {
                add(.altitude, abs(outAlt - srcAlt) <= tolerances.altitudeMeters ? .preserved : .mismatched,
                    String(format: "%.3f m", srcAlt), String(format: "%.3f m", outAlt))
            } else {
                add(.altitude, .missing, String(format: "%.3f m", srcAlt), nil)
            }
        } else {
            add(.altitude, .notPresentInSource, nil, output.location?.altitude.map { String(format: "%.3f m", $0) })
        }

        // Camera strings.
        for (field, src, out) in [(MetadataField.make, source.make, output.make),
                                  (.model, source.model, output.model),
                                  (.software, source.software, output.software)] {
            add(field, compareStrings(src, out), src, out)
        }

        // Video characteristics.
        if let sv = source.video, let ov = output.video {
            let srcRot = "\(sv.rotationDegrees)°" + (MetadataNormalizer.isMirrored(sv.transform) ? " mirrored" : "")
            let outRot = "\(ov.rotationDegrees)°" + (MetadataNormalizer.isMirrored(ov.transform) ? " mirrored" : "")
            add(.orientation, srcRot == outRot ? .preserved : .mismatched, srcRot, outRot)

            let srcRes = "\(sv.displayWidth)×\(sv.displayHeight)"
            let outRes = "\(ov.displayWidth)×\(ov.displayHeight)"
            let resOK = ov.displayWidth == expectation.displayWidth && ov.displayHeight == expectation.displayHeight
            add(.resolution, resOK ? (srcRes == outRes ? .preserved : .changedAsExpected) : .mismatched, srcRes, outRes,
                resOK ? nil : "Expected \(expectation.displayWidth)×\(expectation.displayHeight).")

            let codecOK = expectation.codec.fourCCs.contains(ov.codec)
            let sameFamily = expectation.codec.fourCCs.contains(sv.codec)
            add(.videoCodec, codecOK ? (sameFamily ? .preserved : .changedAsExpected) : .mismatched, sv.codec, ov.codec,
                codecOK ? nil : "Selected \(expectation.codec.rawValue.uppercased()) but the file contains \(ov.codec).")

            add(.frameRate, abs(ov.nominalFrameRate - sv.nominalFrameRate) <= tolerances.frameRateFPS ? .preserved : .mismatched,
                String(format: "%.2f fps", sv.nominalFrameRate), String(format: "%.2f fps", ov.nominalFrameRate))

            let hdr = compareDynamicRange(sv, ov)
            add(.hdr, hdr.0, sv.dynamicRangeDescription, ov.dynamicRangeDescription, hdr.1)
            let dv = compareDolbyVision(sv, ov, mode: expectation.hdrMetadata, rpu: rpu)
            add(.dolbyVision, dv.0, sv.dolbyVision.map { "\($0.profile).\($0.compatibilityID)" },
                ov.dolbyVision.map { "\($0.profile).\($0.compatibilityID)" }, dv.1)
        } else {
            for f in [MetadataField.orientation, .resolution, .videoCodec, .frameRate, .hdr, .dolbyVision] {
                add(f, .unverifiable, nil, nil, "Video track could not be read.")
            }
        }

        // Duration within one source frame.
        let frame = source.video?.minFrameDurationSeconds
            ?? source.video.flatMap { $0.nominalFrameRate > 0 ? 1 / $0.nominalFrameRate : nil } ?? (1.0 / 30)
        let dDur = abs(output.durationSeconds - source.durationSeconds)
        add(.duration, dDur <= frame * tolerances.durationFrames ? .preserved : .mismatched,
            String(format: "%.3f s", source.durationSeconds), String(format: "%.3f s", output.durationSeconds),
            String(format: "Δ %.4f s (tolerance %.4f s)", dDur, frame * tolerances.durationFrames))

        // Audio: track loss is always fatal.
        let srcAudio = source.audioTracks.map { "\($0.formatID.trimmingCharacters(in: .whitespaces)) \($0.channelCount)ch" }.joined(separator: ", ")
        let outAudio = output.audioTracks.map { "\($0.formatID.trimmingCharacters(in: .whitespaces)) \($0.channelCount)ch" }.joined(separator: ", ")
        if source.audioTracks.isEmpty {
            add(.audioTracks, output.audioTracks.isEmpty ? .notPresentInSource : .mismatched, nil, outAudio.isEmpty ? nil : outAudio)
        } else if output.audioTracks.count < source.audioTracks.count {
            add(.audioTracks, .missing, srcAudio, outAudio.isEmpty ? nil : outAudio, "Audio track(s) lost.")
        } else {
            let channelsOK = zip(source.audioTracks, output.audioTracks).allSatisfy { $0.channelCount == $1.channelCount }
            add(.audioTracks, channelsOK && output.audioTracks.count == source.audioTracks.count ? .preserved : .mismatched,
                srcAudio, outAudio)
        }

        let timed = compareTimedMetadata(source: source, output: output, decisions: decisions)
        add(.timedMetadataTracks, timed.0, source.timedMetadataTrackCount > 0 ? "\(source.timedMetadataTrackCount)" : nil,
            output.timedMetadataTrackCount > 0 || source.timedMetadataTrackCount > 0 ? "\(output.timedMetadataTrackCount)" : nil, timed.1)

        rows += compareAdditionalItems(source: source, output: output, decisions: decisions, level: level)
        return rows
    }

    // MARK: - Level 2: PHAsset → PHAsset

    func comparePhotos(source: PhotosProperties, output: PhotosProperties,
                       expectation: Expectation, profile: CompressionProfile) -> [MetadataComparisonResult] {
        var rows: [MetadataComparisonResult] = []
        func add(_ field: MetadataField, _ status: ComparisonStatus, _ original: String?, _ converted: String?, _ detail: String? = nil) {
            rows.append(.init(level: .photosAsset, field: field, key: nil, required: policy.isRequired(field),
                              status: status, original: original, converted: converted, detail: detail))
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        switch (source.creationDate, output.creationDate) {
        case (nil, nil): add(.photosCreationDate, .notPresentInSource, nil, nil)
        case (nil, let o?): add(.photosCreationDate, .mismatched, nil, iso.string(from: o), "Unexpected value.")
        case (let s?, nil): add(.photosCreationDate, .missing, iso.string(from: s), nil)
        case (let s?, let o?):
            add(.photosCreationDate, abs(s.timeIntervalSince(o)) <= tolerances.photosDateSeconds ? .preserved : .mismatched,
                iso.string(from: s), iso.string(from: o))
        }

        let loc = compareLocation(src: source.location, srcRaw: nil, out: output.location, outRaw: nil)
        add(.photosLocation, loc.0, source.location.map(Self.describe), output.location.map(Self.describe), loc.1)

        if source.isFavorite {
            if profile.preserveFavorite {
                add(.photosFavorite, output.isFavorite ? .preserved : .mismatched, "true", "\(output.isFavorite)")
            } else {
                add(.photosFavorite, .changedAsExpected, "true", "\(output.isFavorite)", "Disabled in settings.")
            }
        } else {
            add(.photosFavorite, .notPresentInSource, "false", "\(output.isFavorite)")
        }

        if source.albumIdentifiers.isEmpty {
            add(.photosAlbums, .notPresentInSource, nil, nil)
        } else if !profile.preserveAlbums {
            add(.photosAlbums, .changedAsExpected, "\(source.albumIdentifiers.count)", "\(output.albumIdentifiers.count)", "Disabled in settings.")
        } else {
            let ok = Set(source.albumIdentifiers).isSubset(of: Set(output.albumIdentifiers))
            add(.photosAlbums, ok ? .preserved : .mismatched, "\(source.albumIdentifiers.count)", "\(output.albumIdentifiers.count)",
                ok ? nil : "Some albums could not be recreated (best effort).")
        }

        let dimsOK = output.pixelWidth == expectation.displayWidth && output.pixelHeight == expectation.displayHeight
        add(.photosMediaType, dimsOK && output.duration > 0 ? .preserved : .mismatched,
            "video \(source.pixelWidth)×\(source.pixelHeight)", "video \(output.pixelWidth)×\(output.pixelHeight)",
            dimsOK ? nil : "Expected \(expectation.displayWidth)×\(expectation.displayHeight).")
        return rows
    }

    // MARK: - Helpers

    private func compareCaptureDate(_ s: MetadataSnapshot, _ o: MetadataSnapshot) -> (ComparisonStatus, String?) {
        if let sd = s.captureDate {
            guard let od = o.captureDate else {
                return (.missing, o.captureDateRaw == nil ? nil : "Output date could not be parsed.")
            }
            let delta = abs(sd.timeIntervalSince(od))
            return (delta <= tolerances.captureDateSeconds ? .preserved : .mismatched, String(format: "Δ %.3f s", delta))
        }
        if let sr = MetadataNormalizer.normalizeString(s.captureDateRaw) {
            // No parsable absolute instant (e.g. no time zone) → compare the verbatim string.
            guard let or = MetadataNormalizer.normalizeString(o.captureDateRaw) else { return (.missing, nil) }
            return (sr == or ? .preserved : .mismatched, "Compared verbatim (source records no time zone).")
        }
        return o.captureDateRaw == nil ? (.notPresentInSource, nil) : (.mismatched, "Unexpected value in output.")
    }

    private func compareLocation(src: GeoLocation?, srcRaw: String?, out: GeoLocation?, outRaw: String?) -> (ComparisonStatus, String?) {
        if let s = src {
            guard let o = out else { return (.missing, nil) }
            let dLat = abs(s.latitude - o.latitude), dLon = abs(s.longitude - o.longitude)
            let ok = dLat <= tolerances.coordinateDegrees && dLon <= tolerances.coordinateDegrees
            return (ok ? .preserved : .mismatched, ok ? nil : "Coordinates differ beyond \(tolerances.coordinateDegrees)°.")
        }
        if let sr = srcRaw {
            guard let or = outRaw else { return (.missing, nil) }
            return (sr == or ? .preserved : .mismatched, "Compared verbatim (unparsed ISO 6709).")
        }
        return (out == nil && outRaw == nil) ? (.notPresentInSource, nil) : (.mismatched, "Unexpected value in output.")
    }

    private func compareStrings(_ s: String?, _ o: String?) -> ComparisonStatus {
        let s = MetadataNormalizer.normalizeString(s), o = MetadataNormalizer.normalizeString(o)
        switch (s, o) {
        case (nil, nil): return .notPresentInSource
        case (nil, _?): return .mismatched
        case (_?, nil): return .missing
        case (let a?, let b?): return a == b ? .preserved : .mismatched
        }
    }

    private func compareAdditionalItems(source: MetadataSnapshot, output: MetadataSnapshot,
                                        decisions: [MetadataWriteDecision], level: VerificationLevel) -> [MetadataComparisonResult] {
        var rows: [MetadataComparisonResult] = []
        for item in source.metadataItems {
            guard let id = item.identifier, !Self.primaryIdentifiers.contains(id) else { continue }
            func add(_ status: ComparisonStatus, _ converted: String?, _ detail: String?) {
                rows.append(.init(level: level, field: .additionalMetadata, key: "\(item.scope):\(id)", required: false,
                                  status: status, original: Self.describe(item), converted: converted, detail: detail))
            }
            let decision = decisions.first { $0.identifier == id && $0.scope == item.scope }
            switch decision?.disposition {
            case .intentionallyExcluded?:
                add(.changedAsExpected, nil, decision?.reason)
                continue
            case .incompatible?, .unavailableThroughPublicAPI?:
                add(.unsupported, nil, decision?.reason)
                continue
            default:
                break
            }
            let match = output.metadataItems.first { $0.identifier == id && $0.scope == item.scope }
            guard let match else {
                add(.missing, nil, decision == nil ? "No write decision recorded." : "Written but not found in output (rejected by writer).")
                continue
            }
            let equal = MetadataNormalizer.normalizeString(match.stringValue) == MetadataNormalizer.normalizeString(item.stringValue)
                && match.numberValue == item.numberValue && match.dataLength == item.dataLength
            add(equal ? .preserved : .mismatched, Self.describe(match), nil)
        }
        return rows
    }

    static func describe(_ item: RawMetadataItem) -> String {
        if let s = item.stringValue { return s }
        if let n = item.numberValue { return String(n) }
        if let len = item.dataLength { return "<\(len) bytes>" }
        return "<empty>"
    }

    static func describe(_ g: GeoLocation) -> String {
        var s = String(format: "%.5f, %.5f", g.latitude, g.longitude)
        if let alt = g.altitude { s += String(format: " (%.1f m)", alt) }
        return s
    }

    // MARK: - Dynamic range

    /// HDR must stay HDR with the same transfer function, primaries and matrix, and at least the
    /// source bit depth. An SDR source must not turn into HDR.
    func compareDynamicRange(_ s: VideoTrackInfo, _ o: VideoTrackInfo) -> (ComparisonStatus, String?) {
        guard s.isHDR else {
            return o.isHDR ? (.mismatched, "An SDR source produced an HDR output.") : (.preserved, nil)
        }
        var problems: [String] = []
        if o.transferFunction != s.transferFunction { problems.append("transfer function") }
        if o.colorPrimaries != s.colorPrimaries { problems.append("color primaries") }
        if o.yCbCrMatrix != s.yCbCrMatrix { problems.append("YCbCr matrix") }
        if let sb = s.bitDepth, (o.bitDepth ?? 0) < sb { problems.append("bit depth") }
        return problems.isEmpty ? (.preserved, nil) : (.mismatched, "Changed: " + problems.joined(separator: ", ") + ".")
    }

    /// Dolby Vision per-frame metadata is either regenerated by the encoder or carried over from the
    /// source. Regenerated metadata is reported as an expected change, never as "preserved".
    func compareDolbyVision(_ s: VideoTrackInfo, _ o: VideoTrackInfo, mode: HDRMetadataMode?,
                            rpu: DolbyVisionRPU.Comparison? = nil) -> (ComparisonStatus, String?) {
        guard let src = s.dolbyVision else {
            return (.notPresentInSource, o.dolbyVision != nil ? "The encoder added Dolby Vision metadata to the HLG output." : nil)
        }
        guard let out = o.dolbyVision else {
            return (.missing, "The output is plain HLG without Dolby Vision metadata.")
        }
        guard out.profile == src.profile, out.compatibilityID == src.compatibilityID else {
            return (.mismatched, "Dolby Vision profile changed.")
        }
        switch mode {
        case .preserveOriginal:
            // "Preserved" only with byte-level evidence for every frame.
            guard let rpu else { return (.unverifiable, "Per-frame Dolby Vision metadata was not compared.") }
            let detail = "\(rpu.identicalFrames) of \(rpu.sourceFramesWithRPU) frames carry byte-identical Dolby Vision metadata."
            let complete = rpu.sourceFramesWithRPU > 0 && rpu.identicalFrames == rpu.sourceFramesWithRPU
                && rpu.outputFrames == rpu.sourceFrames
            return (complete ? .preserved : .mismatched, detail)
        case .regenerate, nil:
            return (.changedAsExpected, "Dolby Vision metadata was regenerated by the encoder from the new frames.")
        }
    }

    // MARK: - Timed metadata

    /// Every source track that was not intentionally excluded must reappear with the same
    /// identifiers, sample count and digest (payload bytes + timing).
    func compareTimedMetadata(source: MetadataSnapshot, output: MetadataSnapshot,
                              decisions: [MetadataWriteDecision]) -> (ComparisonStatus, String?) {
        guard source.timedMetadataTrackCount > 0 else { return (.notPresentInSource, nil) }
        guard let src = source.timedMetadataTracks, let out = output.timedMetadataTracks else {
            return (.unverifiable, "Track details were not recorded.")
        }
        let excluded = Set(decisions.filter { $0.scope == "timedMetadataTrack" && $0.disposition != .written }.map(\.identifier))
        let expected = src.filter { !excluded.contains($0.label) }
        let identical = expected.filter { s in
            out.contains { $0.identifiers == s.identifiers && $0.sampleCount == s.sampleCount && $0.digest == s.digest }
        }
        var detail = "\(identical.count) of \(expected.count) tracks byte-identical (samples and timing)."
        if !excluded.isEmpty { detail += " Not copied: \(excluded.sorted().joined(separator: "; "))." }
        for s in expected where !identical.contains(s) {
            guard let o = out.first(where: { $0.identifiers == s.identifiers }) else {
                detail += " Missing: \(s.label)."
                continue
            }
            let content = o.payloadDigest != nil && o.payloadDigest == s.payloadDigest ? "same content" : "different content"
            detail += String(format: " Differs: %@ (%@; samples %d→%d; time %.4f–%.4f s → %.4f–%.4f s).",
                             s.label, content, s.sampleCount, o.sampleCount,
                             s.firstTime ?? -1, s.endTime ?? -1, o.firstTime ?? -1, o.endTime ?? -1)
        }
        if identical.count < expected.count { return (.mismatched, detail) }
        return (excluded.isEmpty ? .preserved : .changedAsExpected, detail)
    }
}
