#if DEBUG
import Observation
import Photos
import SwiftUI
import UIKit

/// DEBUG-only harness for testing with SYNTHETIC videos (Scripts/make_fixtures.sh).
///
/// Safety model:
/// - Fixtures are copied into the app's Documents/Fixtures folder by the developer
///   (`simctl` / `devicectl`) and imported into Photos by this harness.
/// - Their identifiers are recorded in a manifest; in fixture mode the pipeline and the Library
///   only accept identifiers from that manifest (FixtureGuard).
/// - On a real device the developer grants *Limited* access with no user items selected, so iOS
///   itself only exposes assets created by this app.
///
/// Launch arguments: `-RMFixtureMode YES` (guard only) or `-RMRunFixtureSuite YES` (guard + import +
/// run all fixtures + write Documents/fixture_suite_report.json).
@MainActor
@Observable
final class FixtureHarness {
    static let shared = FixtureHarness()

    struct Manifest: Codable {
        struct Entry: Codable {
            var filename: String
            var localIdentifier: String
            /// A throwaway clip the developer recorded for HDR testing (not a synthetic fixture).
            var isUserClip: Bool? = nil
        }
        var assets: [Entry] = []
        var outputs: [String] = []
    }

    private(set) var manifest = Manifest()
    private(set) var status = ""
    private(set) var isRunning = false

    private let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var manifestURL: URL { documents.appendingPathComponent("fixture_manifest.json") }
    private var fixturesDir: URL { documents.appendingPathComponent("Fixtures", isDirectory: true) }
    private var reportURL: URL { documents.appendingPathComponent("fixture_suite_report.json") }
    nonisolated static let albumTitle = "ReelMemento Test Fixtures"

    /// The manifest is read at first use in every launch mode, so cleanup works after a normal
    /// launch and no later save can overwrite it with an empty in-memory list.
    private init() {
        if let data = try? Data(contentsOf: manifestURL), let m = try? JSONDecoder().decode(Manifest.self, from: data) {
            manifest = m
        }
    }

    func handleLaunch(model: AppModel) async {
        if UserDefaults.standard.bool(forKey: "RMDolbyVisionProbe") {
            await runDolbyVisionProbe(model: model)
        } else if UserDefaults.standard.bool(forKey: "RMRunFixtureSuite") {
            await runSuite(model: model)
        }
    }

    // MARK: Import

    func importFixtures(model: AppModel) async {
        let auth = await model.library.requestAuthorization()
        guard auth == .authorized || auth == .limited else {
            status = "Photos access not granted (\(auth.rawValue))."
            return
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("RM_") && $0.pathExtension.lowercased() == "mov" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            status = "No fixtures in Documents/Fixtures. Copy the output of Scripts/make_fixtures.sh first."
            return
        }
        if UserDefaults.standard.bool(forKey: "RMAdoptTestClip") { adoptTestClip(model: model) }
        // Drop manifest entries whose asset no longer exists.
        manifest.assets.removeAll { model.library.asset(for: $0.localIdentifier) == nil }
        var imported = 0
        for file in files where !manifest.assets.contains(where: { $0.filename == file.lastPathComponent }) {
            do {
                // The landscape fixture is marked favorite to exercise favorite preservation.
                let favorite = file.lastPathComponent.contains("Landscape")
                let id = try await Self.createAsset(from: file, favorite: favorite)
                manifest.assets.append(.init(filename: file.lastPathComponent, localIdentifier: id))
                imported += 1
            } catch {
                status = "Import failed for \(file.lastPathComponent): \(error.localizedDescription)"
            }
        }
        await Self.addToTestAlbum(ids: manifest.assets.filter { $0.isUserClip != true }.map(\.localIdentifier))
        saveManifest()
        model.fixtureGuard.setAllowed(Set(manifest.assets.map(\.localIdentifier)))
        model.libraryRevision += 1
        status = "Imported \(imported) new fixture(s); \(manifest.assets.count) in manifest."
    }

    /// Creation date and location are NOT set here: Photos derives them from the file metadata,
    /// like it does for camera recordings.
    /// `nonisolated`: PhotoKit runs change blocks on its own queue, so they must not inherit
    /// this class's MainActor isolation (Swift 6 checks this at runtime).
    private nonisolated static func createAsset(from file: URL, favorite: Bool) async throws -> String {
        let box = OSAllocatedUnfairLockBox<String?>(nil)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = file.lastPathComponent
            options.shouldMoveFile = false
            request.addResource(with: .video, fileURL: file, options: options)
            request.isFavorite = favorite
            box.value = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let id = box.value else { throw ReelMementoError.photosImportFailed("no placeholder") }
        return id
    }

    /// Best effort: albums may be unavailable under Limited access.
    private nonisolated static func addToTestAlbum(ids: [String]) async {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", Self.albumTitle)
        let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try? await PHPhotoLibrary.shared().performChanges {
            let request: PHAssetCollectionChangeRequest?
            if let existing {
                request = PHAssetCollectionChangeRequest(for: existing)
            } else {
                request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: Self.albumTitle)
            }
            request?.addAssets(assets)
        }
    }

    // MARK: Test clip

    /// Adopts the developer's throwaway HDR test clip: the NEWEST video visible to the app that is
    /// not a fixture or an output, and only if it is about 10 seconds long. Anything else is refused.
    /// Only under Limited access, where the developer adds exactly that clip to the selection: with Full
    /// Access the newest ~10 s video could be any real recording.
    func adoptTestClip(model: AppModel) {
        guard !manifest.assets.contains(where: { $0.isUserClip == true }) else { return }
        guard model.library.authorizationStatus() == .limited else {
            status = "Test clip needs Limited Photos access (only the clip selected). Nothing was adopted."
            return
        }
        let known = Set(manifest.assets.map(\.localIdentifier) + manifest.outputs)
        guard let newest = model.library.fetchVideos(newestFirst: true).first(where: { !known.contains($0.id) }) else {
            status = "No test clip visible. Add the 10 s clip to the app's photo selection."
            return
        }
        guard (9.0...11.0).contains(newest.duration) else {
            status = String(format: "Newest video is %.1f s, not the ~10 s test clip; not adopted.", newest.duration)
            return
        }
        manifest.assets.append(.init(filename: "UserTestClip", localIdentifier: newest.id, isUserClip: true))
        saveManifest()
        model.fixtureGuard.setAllowed(Set(manifest.assets.map(\.localIdentifier)))
        model.libraryRevision += 1
    }

    private var userClipIDs: Set<String> { Set(manifest.assets.filter { $0.isUserClip == true }.map(\.localIdentifier)) }

    // MARK: Suite

    func runSuite(model: AppModel) async {
        guard model.fixtureGuard.enabled else {
            status = "Relaunch with -RMFixtureMode YES to run the suite."
            return
        }
        isRunning = true
        defer { isRunning = false }
        let started = Date()
        #if !targetEnvironment(simulator)
        // Project rule: on a device the suite only runs with Limited access and nothing selected, so iOS
        // exposes nothing but the items this app creates.
        let auth = await model.library.requestAuthorization()
        guard auth == .limited else {
            model.selectedTab = .activity
            status = "Suite refused: on a device choose Limit Access with nothing selected (status \(auth.rawValue))."
            writeReport(started: started, jobs: [], note: status)
            return
        }
        #endif
        await importFixtures(model: model)
        guard !manifest.assets.isEmpty else { writeReport(started: started, jobs: [], note: status); return }

        var plan: [(String, CompressionProfile)] = manifest.assets.map { ($0.localIdentifier, CompressionProfile.default) }
        if let landscape = manifest.assets.first(where: { $0.filename.contains("Landscape") }) {
            var alt = CompressionProfile.default
            alt.codec = .h264
            alt.resolution = .p720
            plan.append((landscape.localIdentifier, alt))
            // Quality levels and the extra presets, compared against the default (1080p, standard).
            var high = CompressionProfile.default
            high.resolution = .p1440
            high.quality = .high
            plan.append((landscape.localIdentifier, high))
            var compact = CompressionProfile.default
            compact.resolution = .p540
            compact.quality = .compact
            plan.append((landscape.localIdentifier, compact))
        }
        let before = Set(model.queue.jobs.map(\.id))
        for (id, profile) in plan {
            let name = manifest.assets.first { $0.localIdentifier == id }?.filename
            model.queue.enqueue(assetIDs: [id], filenames: name.map { [id: $0] } ?? [:], profile: profile)
        }
        let suiteIDs = Set(model.queue.jobs.map(\.id)).subtracting(before)
        model.selectedTab = .activity
        status = "Running \(suiteIDs.count) jobs…"

        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            let jobs = model.queue.jobs.filter { suiteIDs.contains($0.id) }
            if jobs.allSatisfy({ $0.state.isTerminal }) { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let jobs = model.queue.jobs.filter { suiteIDs.contains($0.id) }
        manifest.outputs += jobs.compactMap(\.outputAssetID)
        saveManifest()
        writeReport(started: started, jobs: jobs, note: nil)
        let summary = Dictionary(grouping: jobs, by: \.state).map { "\($0.key.rawValue)=\($0.value.count)" }.sorted().joined(separator: ", ")
        status = "Suite finished: \(summary)"
    }

    private func writeReport(started: Date, jobs: [ConversionJob], note: String?) {
        struct Row: Codable { var level, field: String; var key: String?; var required: Bool; var status: String
                              var original, converted, detail: String? }
        struct JobEntry: Codable {
            var isUserClip: Bool
            var fixture: String?; var profile: CompressionProfile; var state: String
            var error: JobError?; var unsupportedReason: String?; var outcome: String?
            var originalBytes: Int64?; var outputBytes: Int64?; var bytesSaved: Int64?
            var outputAssetCreated: Bool; var elapsedSeconds: Double; var rows: [Row]
        }
        struct Suite: Codable {
            var device: String; var systemVersion: String; var startedAt: Date; var finishedAt: Date
            var note: String?; var jobs: [JobEntry]
        }
        let userClips = userClipIDs
        let entries = jobs.map { j in
            let isClip = userClips.contains(j.sourceAssetID)
            return JobEntry(isUserClip: isClip, fixture: isClip ? "UserTestClip" : j.sourceFilename, profile: j.profile, state: j.state.rawValue, error: j.error,
                     unsupportedReason: j.unsupportedReason, outcome: j.report?.outcome?.rawValue,
                     originalBytes: j.report?.originalFileSize, outputBytes: j.report?.outputFileSize,
                     bytesSaved: j.report?.bytesSaved, outputAssetCreated: j.outputAssetID != nil,
                     elapsedSeconds: j.updatedAt.timeIntervalSince(j.createdAt),
                     rows: (j.report?.results ?? []).map { r in
                         // The developer's own clip carries their real location: never write it out.
                         let redact = isClip && Self.isLocationRow(r)
                         return Row(level: r.level.rawValue, field: r.field.rawValue, key: r.key, required: r.required,
                                    status: r.status.rawValue,
                                    original: redact ? r.original.map { _ in "[redacted]" } : r.original,
                                    converted: redact ? r.converted.map { _ in "[redacted]" } : r.converted,
                                    detail: redact ? nil : r.detail)
                     })
        }
        // Device model only — never the user-assigned device name.
        let suite = Suite(device: Self.hardwareModel(), systemVersion: UIDevice.current.systemVersion,
                          startedAt: started, finishedAt: Date(), note: note, jobs: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(suite).write(to: reportURL, options: .atomic)
    }

    static func isLocationRow(_ r: MetadataComparisonResult) -> Bool {
        if [.location, .altitude, .photosLocation].contains(r.field) { return true }
        let key = (r.key ?? "").lowercased()
        return key.contains("location") || key.contains("xyz") || key.contains("gps")
    }

    private static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    // MARK: Dolby Vision probe (no Photos writes)

    struct ProbeVariant: Codable {
        var mode: String
        var error: String?
        var outputBytes: Int64?
        var dynamicRange: String?
        var hdrStatus: String?
        var hdrDetail: String?
        var dolbyVisionStatus: String?
        var luminanceStatus: String?
        var luminance: String?
        var luminanceDetail: String?
        var timedMetadataStatus: String?
        /// Per-sample timing differences of tracks whose digest differs (diagnostics).
        var timingDiffs: [String]?
        var timedMetadataDetail: String?
        var rpu: DolbyVisionRPU.Comparison?
        var seconds: Double
    }
    struct ProbeReport: Codable {
        var device: String; var systemVersion: String; var note: String?
        var sourceDynamicRange: String?; var sourceCodec: String?; var sourceSize: String?
        var sourceFPS: Double?; var sourceBitrate: Double?; var sourceBytes: Int64?; var durationSeconds: Double?
        var sourceLuminance: String?
        /// Track identifiers and sample counts only (no values).
        var sourceTimedTracks: [String]?
        var variants: [ProbeVariant]
        /// Fraction of frames whose RPU is byte-identical between the two variants.
        var variantsIdenticalRatio: Double?
    }

    /// Transcodes the adopted test clip twice (regenerate vs. preserve original Dolby Vision
    /// metadata) into a temporary folder, compares per-frame RPUs and brightness, writes
    /// Documents/dv_probe_report.json and deletes the temporary files. Nothing is saved to Photos.
    func runDolbyVisionProbe(model: AppModel) async {
        isRunning = true
        defer { isRunning = false }
        model.selectedTab = .activity
        status = "Probing…"
        let auth = await model.library.requestAuthorization()
        guard auth == .authorized || auth == .limited else { status = "Probe finished: no Photos access"; return }
        adoptTestClip(model: model)
        guard let clip = manifest.assets.first(where: { $0.isUserClip == true }),
              model.library.asset(for: clip.localIdentifier) != nil else {
            writeProbe(ProbeReport(device: Self.hardwareModel(), systemVersion: UIDevice.current.systemVersion,
                                   note: status, variants: []))
            status = "Probe finished: no test clip (\(status))"
            return
        }
        let report = await Self.probe(assetID: clip.localIdentifier, device: Self.hardwareModel(),
                                      system: UIDevice.current.systemVersion)
        writeProbe(report)
        let summary = report.variants.map { "\($0.mode): rpu \($0.rpu.map { String(format: "%.0f%%", $0.identicalRatio * 100) } ?? "-")" }
        status = "Probe finished: " + (report.note ?? summary.joined(separator: ", "))
    }

    /// Lists (pts, duration) differences per timed metadata track, matched by identifiers.
    private nonisolated static func timingDiffs(source: URL, output: URL) async throws -> [String] {
        func timings(_ url: URL) async throws -> [String: [(Double, Double, CMTimeScale)]] {
            let asset = AVURLAsset(url: url)
            var result: [String: [(Double, Double, CMTimeScale)]] = [:]
            for track in try await asset.loadTracks(withMediaType: .metadata) {
                let desc = try await track.load(.formatDescriptions).first
                let key = (desc.flatMap { CMMetadataFormatDescriptionGetIdentifiers($0) as? [String] } ?? []).sorted().joined(separator: ",")
                let reader = try AVAssetReader(asset: asset)
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                reader.add(out)
                reader.startReading()
                var list: [(Double, Double, CMTimeScale)] = []
                while let s = out.copyNextSampleBuffer() {
                    guard CMSampleBufferGetNumSamples(s) > 0 else { continue }
                    let p = CMSampleBufferGetPresentationTimeStamp(s)
                    list.append((p.seconds, CMSampleBufferGetDuration(s).seconds, p.timescale))
                }
                result[key] = list
            }
            return result
        }
        let a = try await timings(source), b = try await timings(output)
        var lines: [String] = []
        // Presentation ranges (after edit lists) of every track, plus the movie duration.
        for (name, url) in [("source", source), ("output", output)] {
            let asset = AVURLAsset(url: url)
            var parts = [String(format: "%@ movie %.6f", name, try await asset.load(.duration).seconds)]
            for track in try await asset.load(.tracks) {
                let range = try await track.load(.timeRange)
                let segments = try await track.load(.segments)
                let ts = try await track.load(.naturalTimeScale)
                parts.append(String(format: "%@#%d ts%d %.6f–%.6f edits=%d", track.mediaType.rawValue, track.trackID, ts,
                                    range.start.seconds, range.end.seconds, segments.count))
            }
            lines.append(parts.joined(separator: " | "))
        }
        for (key, sa) in a {
            guard let sb = b[key], sa.count == sb.count else { continue }
            let diffs = zip(sa, sb).enumerated().filter { abs($1.0.0 - $1.1.0) > 1e-6 || abs($1.0.1 - $1.1.1) > 1e-6 }
            guard !diffs.isEmpty else { continue }
            lines.append("\(key): \(diffs.count) of \(sa.count) samples differ; timescale \(sa[0].2)→\(sb[0].2)")
            for (i, pair) in diffs.prefix(4) + diffs.suffix(2) {
                lines.append(String(format: "  #%d pts %.6f→%.6f dur %.6f→%.6f", i, pair.0.0, pair.1.0, pair.0.1, pair.1.1))
            }
        }
        return lines
    }

    private func writeProbe(_ report: ProbeReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(report).write(to: documents.appendingPathComponent("dv_probe_report.json"), options: .atomic)
    }

    private nonisolated static func probe(assetID: String, device: String, system: String) async -> ProbeReport {
        var report = ProbeReport(device: device, systemVersion: system, variants: [])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dv-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let exported = try await AssetResourceLoader().exportOriginal(assetID: assetID, to: dir) { _ in }
            let source = try await MetadataReader().read(fileURL: exported.fileURL)
            report.sourceDynamicRange = source.video?.dynamicRangeDescription
            report.sourceCodec = source.video?.codec
            report.sourceSize = source.video.map { "\($0.displayWidth)×\($0.displayHeight)" }
            report.sourceFPS = source.video?.nominalFrameRate
            report.sourceBitrate = source.video?.estimatedDataRate
            report.sourceBytes = source.fileSize
            report.durationSeconds = source.durationSeconds
            report.sourceTimedTracks = source.timedMetadataTracks?.map {
                "\($0.formatSubtype) [\($0.label)] samples=\($0.sampleCount) bytes=\($0.payloadBytes) describesVideo=\($0.describesVideo)"
            }
            if let reason = FormatInspector.unsupportedReason(snapshot: source, codec: .hevc) {
                report.note = "Unsupported: \(reason)"
                return report
            }
            let sourceRPU = try await DolbyVisionRPU.extract(fileURL: exported.fileURL)
            let validator = MetadataValidator(policy: MetadataPreservationPolicy(strictMode: true))
            var outputs: [HDRMetadataMode: [Int64: Data?]] = [:]
            for mode in [HDRMetadataMode.regenerate, .preserveOriginal] {
                let started = Date()
                var v = ProbeVariant(mode: mode.rawValue, seconds: 0)
                let out = dir.appendingPathComponent("\(mode.rawValue).mov")
                do {
                    var transcoder = VideoTranscoder()
                    transcoder.hdrMetadataMode = mode
                    let result = try await transcoder.transcode(source: exported.fileURL, output: out, profile: .default) { _ in }
                    let output = try await MetadataReader().read(fileURL: out)
                    let timed = validator.compareTimedMetadata(source: source, output: output, decisions: result.writeDecisions)
                    v.timedMetadataStatus = timed.0.rawValue
                    v.timedMetadataDetail = timed.1
                    if timed.0 == .mismatched { v.timingDiffs = try await Self.timingDiffs(source: exported.fileURL, output: out) }
                    v.outputBytes = output.fileSize
                    v.dynamicRange = output.video?.dynamicRangeDescription
                    if let sv = source.video, let ov = output.video {
                        let hdr = validator.compareDynamicRange(sv, ov)
                        v.hdrStatus = hdr.0.rawValue
                        v.hdrDetail = hdr.1
                        v.dolbyVisionStatus = validator.compareDolbyVision(sv, ov, mode: mode).0.rawValue
                    }
                    let lum = await LuminanceProbe().compare(source: exported.fileURL, output: out, level: .file,
                                                             policy: MetadataPreservationPolicy(strictMode: true))
                    v.luminanceStatus = lum.status.rawValue
                    report.sourceLuminance = lum.original
                    v.luminance = lum.converted
                    v.luminanceDetail = lum.detail
                    let rpu = try await DolbyVisionRPU.extract(fileURL: out)
                    outputs[mode] = rpu
                    v.rpu = DolbyVisionRPU.compare(source: sourceRPU, output: rpu)
                } catch {
                    v.error = String(describing: error)
                }
                v.seconds = Date().timeIntervalSince(started)
                try? FileManager.default.removeItem(at: out)
                report.variants.append(v)
            }
            if let a = outputs[.regenerate], let b = outputs[.preserveOriginal] {
                let c = DolbyVisionRPU.compare(source: a, output: b)
                report.variantsIdenticalRatio = c.identicalRatio
            }
        } catch {
            report.note = "Probe failed: \(error)"
        }
        return report
    }

    // MARK: Cleanup

    /// Deletes ONLY manifest fixtures and the outputs created from them. The developer's test clip is
    /// deleted only under Limited access (iOS then exposes nothing else), so a clip adopted by mistake
    /// under Full Access in an older build is kept. iOS shows its own confirmation dialog; nothing
    /// else in the library is touched.
    func deleteTestAssets(model: AppModel) async {
        let includeClip = model.library.authorizationStatus() == .limited
        let kept = manifest.assets.filter { $0.isUserClip == true && !includeClip }
        let ids = manifest.assets.filter { $0.isUserClip != true || includeClip }.map(\.localIdentifier) + manifest.outputs
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { status = "Nothing to delete."; return }
        do {
            try await Self.delete(assets)
            manifest = Manifest(assets: kept)
            saveManifest()
            status = "Deleted \(assets.count) test item(s)." + (kept.isEmpty ? "" : " Test clip kept (needs Limited access).")
        } catch {
            status = "Delete cancelled or failed: \(error.localizedDescription)"
        }
    }

    // MARK: Recovery when the manifest was lost

    struct RecoveredItems {
        var fixtures: [String] = []
        var outputs: [String] = []
        var kept = 0
        var all: [String] { fixtures + outputs }
    }
    private(set) var recovered: RecoveredItems?

    /// Finds test items by name without the manifest. Only runs under Limited access, where iOS
    /// exposes nothing but the developer's selected test clip and items this app created.
    /// Matches only synthetic fixtures (`RM_*.mov`) and the copies made from them (`RM_*_RM1080p.MOV`).
    /// The test clip and copies of any other video are kept: by name alone they cannot be told apart
    /// from real recordings, and a copy may be the user's only remaining version.
    func findTestItemsWithoutManifest(model: AppModel) {
        recovered = nil
        guard model.library.authorizationStatus() == .limited else {
            status = "Recovery needs Limited Photos access (only the test clip selected). Nothing was searched."
            return
        }
        var found = RecoveredItems()
        for video in model.library.fetchVideos() {
            let name = model.library.originalResourceInfo(for: video.id)?.filename ?? ""
            if Self.isOutputName(name) {
                found.outputs.append(video.id)
            } else if Self.isFixtureName(name) {
                found.fixtures.append(video.id)
            } else {
                found.kept += 1
            }
        }
        recovered = found
        status = "Found \(found.fixtures.count) fixture(s) and \(found.outputs.count) fixture output(s). "
            + "\(found.kept) other item(s) will be kept; delete the test clip and its copies in Photos."
    }

    func deleteRecovered() async {
        guard let ids = recovered?.all, !ids.isEmpty else { status = "Nothing to delete."; return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        do {
            try await Self.delete(assets)
            manifest = Manifest(assets: manifest.assets.filter { $0.isUserClip == true })   // the clip was kept
            saveManifest()
            recovered = nil
            status = "Deleted \(assets.count) test item(s)."
        } catch {
            status = "Delete cancelled or failed: \(error.localizedDescription)"
        }
    }

    nonisolated static func isFixtureName(_ name: String) -> Bool {
        name.hasPrefix("RM_") && name.lowercased().hasSuffix(".mov")
    }

    /// Copies made from a synthetic fixture only.
    nonisolated static func isOutputName(_ name: String) -> Bool {
        isFixtureName(name) && VideoSaveService.isOutputFilename(name)
    }

    private nonisolated static func delete(_ assets: PHFetchResult<PHAsset>) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }

    // MARK: Manifest

    func loadManifest(into guardrail: FixtureGuard) {
        guardrail.setAllowed(Set(manifest.assets.map(\.localIdentifier)))
    }

    private func saveManifest() {
        try? JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
    }
}

struct FixtureToolsView: View {
    @Environment(AppModel.self) private var model
    @State private var harness = FixtureHarness.shared

    var body: some View {
        Form {
            Section {
                LabeledContent("Fixture mode", value: model.fixtureGuard.enabled ? "ON" : "OFF")
                LabeledContent("Fixtures in manifest", value: "\(harness.manifest.assets.count)")
                LabeledContent("Outputs created", value: "\(harness.manifest.outputs.count)")
            } footer: {
                Text("Synthetic test videos only. Fixture mode is enabled with the launch argument -RMFixtureMode YES.")
            }
            Section {
                Button("Import fixtures from Documents/Fixtures") { Task { await harness.importFixtures(model: model) } }
                Button("Run fixture suite") { Task { await harness.runSuite(model: model) } }
                    .disabled(!model.fixtureGuard.enabled || harness.isRunning)
                Button("Delete test items from Photos", role: .destructive) { Task { await harness.deleteTestAssets(model: model) } }
            }
            Section {
                Button("Find test items without the manifest") { harness.findTestItemsWithoutManifest(model: model) }
                    .accessibilityIdentifier("findTestItems")
                if let found = harness.recovered, !found.all.isEmpty {
                    Button("Delete \(found.all.count) found items", role: .destructive) { Task { await harness.deleteRecovered() } }
                }
            } footer: {
                Text("Only with Limited Photos access. Matches RM_ test videos and the copies made from them; everything else, including the test clip, is kept.")
            }
            if !harness.status.isEmpty {
                Section("Status") {
                    Text(harness.status).font(.footnote.monospaced()).accessibilityIdentifier("fixtureToolsStatus")
                }
            }
        }
        .navigationTitle("Test Fixtures")
    }
}
#endif
