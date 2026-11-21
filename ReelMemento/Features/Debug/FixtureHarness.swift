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
        struct Entry: Codable { var filename: String; var localIdentifier: String }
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

    func handleLaunch(model: AppModel) async {
        if UserDefaults.standard.bool(forKey: "RMRunFixtureSuite") {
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
        await Self.addToTestAlbum(ids: manifest.assets.map(\.localIdentifier))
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

    // MARK: Suite

    func runSuite(model: AppModel) async {
        guard model.fixtureGuard.enabled else {
            status = "Relaunch with -RMFixtureMode YES to run the suite."
            return
        }
        isRunning = true
        defer { isRunning = false }
        let started = Date()
        await importFixtures(model: model)
        guard !manifest.assets.isEmpty else { writeReport(started: started, jobs: [], note: status); return }

        var plan: [(String, CompressionProfile)] = manifest.assets.map { ($0.localIdentifier, CompressionProfile.default) }
        if let landscape = manifest.assets.first(where: { $0.filename.contains("Landscape") }) {
            var alt = CompressionProfile.default
            alt.codec = .h264
            alt.resolution = .p720
            plan.append((landscape.localIdentifier, alt))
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
            var fixture: String?; var profile: CompressionProfile; var state: String
            var error: JobError?; var unsupportedReason: String?; var outcome: String?
            var originalBytes: Int64?; var outputBytes: Int64?; var bytesSaved: Int64?
            var outputAssetCreated: Bool; var elapsedSeconds: Double; var rows: [Row]
        }
        struct Suite: Codable {
            var device: String; var systemVersion: String; var startedAt: Date; var finishedAt: Date
            var note: String?; var jobs: [JobEntry]
        }
        let entries = jobs.map { j in
            JobEntry(fixture: j.sourceFilename, profile: j.profile, state: j.state.rawValue, error: j.error,
                     unsupportedReason: j.unsupportedReason, outcome: j.report?.outcome?.rawValue,
                     originalBytes: j.report?.originalFileSize, outputBytes: j.report?.outputFileSize,
                     bytesSaved: j.report?.bytesSaved, outputAssetCreated: j.outputAssetID != nil,
                     elapsedSeconds: j.updatedAt.timeIntervalSince(j.createdAt),
                     rows: (j.report?.results ?? []).map {
                         Row(level: $0.level.rawValue, field: $0.field.rawValue, key: $0.key, required: $0.required,
                             status: $0.status.rawValue, original: $0.original, converted: $0.converted, detail: $0.detail)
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

    private static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    // MARK: Cleanup

    /// Deletes ONLY manifest fixtures and the outputs created from them. iOS shows its own
    /// confirmation dialog; nothing else in the library is touched.
    func deleteTestAssets() async {
        let ids = manifest.assets.map(\.localIdentifier) + manifest.outputs
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { status = "Nothing to delete."; return }
        do {
            try await Self.delete(assets)
            manifest = Manifest()
            saveManifest()
            status = "Deleted \(assets.count) test item(s)."
        } catch {
            status = "Delete cancelled or failed: \(error.localizedDescription)"
        }
    }

    private nonisolated static func delete(_ assets: PHFetchResult<PHAsset>) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }

    // MARK: Manifest

    func loadManifest(into guardrail: FixtureGuard) {
        if let data = try? Data(contentsOf: manifestURL), let m = try? JSONDecoder().decode(Manifest.self, from: data) {
            manifest = m
        }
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
                Button("Delete test items from Photos", role: .destructive) { Task { await harness.deleteTestAssets() } }
            }
            if !harness.status.isEmpty {
                Section("Status") { Text(harness.status).font(.footnote.monospaced()) }
            }
        }
        .navigationTitle("Test Fixtures")
    }
}
#endif
