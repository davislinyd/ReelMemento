import BackgroundTasks
import Observation
import Photos
import SwiftUI
import UIKit

/// User defaults for new jobs.
@MainActor
@Observable
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults

    var resolution: ResolutionPreset { didSet { defaults.set(resolution.rawValue, forKey: "resolution") } }
    var codec: OutputCodec { didSet { defaults.set(codec.rawValue, forKey: "codec") } }
    var quality: QualityLevel { didSet { defaults.set(quality.rawValue, forKey: "quality") } }
    var strictMode: Bool { didSet { defaults.set(strictMode, forKey: "strictMode") } }
    var preserveFavorite: Bool { didSet { defaults.set(preserveFavorite, forKey: "preserveFavorite") } }
    var preserveAlbums: Bool { didSet { defaults.set(preserveAlbums, forKey: "preserveAlbums") } }
    var appearance: Appearance { didSet { defaults.set(appearance.rawValue, forKey: "appearance") } }
    var rememberLibraryQuery: Bool {
        didSet {
            defaults.set(rememberLibraryQuery, forKey: "rememberLibraryQuery")
            persistLibraryQuery()
        }
    }
    /// Library sort and filters; saved only while `rememberLibraryQuery` is on.
    var libraryQuery: LibraryQuery { didSet { persistLibraryQuery() } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let d = CompressionProfile.default
        resolution = defaults.string(forKey: "resolution").flatMap(ResolutionPreset.init) ?? d.resolution
        codec = defaults.string(forKey: "codec").flatMap(OutputCodec.init) ?? d.codec
        quality = defaults.string(forKey: "quality").flatMap(QualityLevel.init) ?? d.quality
        strictMode = defaults.object(forKey: "strictMode") as? Bool ?? d.strictMode
        preserveFavorite = defaults.object(forKey: "preserveFavorite") as? Bool ?? d.preserveFavorite
        preserveAlbums = defaults.object(forKey: "preserveAlbums") as? Bool ?? d.preserveAlbums
        appearance = defaults.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
        let remember = defaults.bool(forKey: "rememberLibraryQuery")
        rememberLibraryQuery = remember
        // Saved data that no longer decodes (for example a removed filter) falls back to the defaults.
        libraryQuery = (remember ? defaults.data(forKey: "libraryQuery") : nil)
            .flatMap { try? JSONDecoder().decode(LibraryQuery.self, from: $0) } ?? LibraryQuery()
    }

    private func persistLibraryQuery() {
        if rememberLibraryQuery, let data = try? JSONEncoder().encode(libraryQuery) {
            defaults.set(data, forKey: "libraryQuery")
        } else {
            defaults.removeObject(forKey: "libraryQuery")
        }
    }

    var profile: CompressionProfile {
        CompressionProfile(resolution: resolution, codec: codec, quality: quality, strictMode: strictMode,
                           preserveFavorite: preserveFavorite, preserveAlbums: preserveAlbums)
    }
}

/// App color scheme chosen in Settings; `.system` follows iOS.
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum AppTab: Hashable {
    case library, compress, activity, settings
}

/// Composition root. Views receive this through the environment.
@MainActor
@Observable
final class AppModel {
    let settings: AppSettings
    let library: PhotoLibraryService
    let sizeIndex: VideoSizeIndex
    let queue: ConversionQueue
    let copyIndex: CopyIndex
    var selectedTab: AppTab = .library
    /// Library navigation, cleared to return to the grid when an asset is revealed.
    var libraryPath: [VideoAsset] = []
    /// Asset the Library scrolls to and highlights (set from Activity). Photos has no public API to
    /// show a specific item, so this is the closest equivalent.
    var revealAssetID: String?
    /// Asset identifiers selected in the Library and handed to the Compress tab.
    var selection: Set<String> = []
    /// Bumped when the set of visible assets changes outside PhotoKit notifications (fixture mode).
    var libraryRevision = 0
    /// Restricts processing and listing to the synthetic DEBUG fixtures (see FixtureHarness).
    let fixtureGuard: FixtureGuard

    init() {
        let settings = AppSettings()
        let library = PhotoLibraryService()
        let fixtureGuard = FixtureGuard(enabled: FixtureGuard.isRequestedByLaunchArguments)
        let thermal = ThermalGate()
        var pipeline = ConversionPipeline()
        pipeline.transcoder.thermalGate = thermal
        if fixtureGuard.enabled {
            pipeline.isSourceAllowed = { fixtureGuard.allows($0) }
        }
        let saver = VideoSaveService()
        let backgroundTask = BackgroundTaskHolder()
        self.settings = settings
        self.library = library
        // A simulated iCloud-only run must neither read nor overwrite real measured sizes.
        let sizeIndex = VideoSizeIndex(library: library, cacheURL: PhotoLibraryService.simulatesICloudOnly
                                       ? nil : VideoSizeIndex.defaultCacheURL)
        self.sizeIndex = sizeIndex
        self.fixtureGuard = fixtureGuard
        let copyIndex = CopyIndex(library: library)
        self.copyIndex = copyIndex
        #if DEBUG
        // Load the allow-list before any view queries the library.
        if fixtureGuard.enabled { FixtureHarness.shared.loadManifest(into: fixtureGuard) }
        #endif
        let queue = ConversionQueue(
            pipeline: pipeline,
            store: JobStore(),
            duplicateCandidates: { saver.duplicateCandidates(sourceAssetID: $0, expectedDuration: $1) },
            thermal: thermal,
            lifecycle: QueueLifecycle(
                processingStarted: {
                    // Keep the screen awake in the foreground, and ask iOS to keep running when the
                    // user switches to another app.
                    UIApplication.shared.isIdleTimerDisabled = true
                    backgroundTask.begin(title: String(localized: "Compressing videos"))
                },
                processingStopped: {
                    UIApplication.shared.isIdleTimerDisabled = false
                    backgroundTask.end()
                },
                progressChanged: { fraction, finished, total in
                    backgroundTask.update(fraction: fraction,
                                          subtitle: String(localized: "Video \(min(finished + 1, total)) of \(total)"))
                },
                jobCompleted: { job in
                    copyIndex.record(job)
                    if let bytes = job.report?.originalFileSize { sizeIndex.recordMeasured(bytes, for: job.sourceAssetID) }
                }))
        self.queue = queue
        backgroundTask.onExpiration = { [weak queue] in queue?.handleBackgroundExpiration() }
    }

    func showInLibrary(_ assetID: String) {
        libraryPath = []
        revealAssetID = assetID
        selectedTab = .library
    }
}

/// Background execution while the queue runs. On iOS 26+ a `BGContinuedProcessingTask` keeps the work
/// going after the user leaves the app (the system shows its progress and lets the user stop it).
/// Otherwise, or when the system declines, `beginBackgroundTask` grants only a short grace period.
/// Either way, when time runs out `onExpiration` is called and the work must stop.
@MainActor
final class BackgroundTaskHolder {
    private static let identifierPrefix = "com.reelmemento.app.conversion."
    private var legacyID: UIBackgroundTaskIdentifier = .invalid
    /// Identifier of the submitted continued-processing request, until `end()`.
    private var requestID: String?
    /// The running `BGContinuedProcessingTask` once the system launched it.
    private var task: BGTask?
    private var fraction = 0.0
    private var subtitle = ""
    var onExpiration: (() -> Void)?

    func begin(title: String) {
        guard legacyID == .invalid, requestID == nil else { return }
        if #available(iOS 26, *), submitContinued(title: title) { return }
        legacyID = UIApplication.shared.beginBackgroundTask(withName: "ReelMemento.conversion") { [weak self] in
            MainActor.assumeIsolated { self?.expire() }
        }
    }

    /// Progress must keep moving, or the system treats the task as stalled and stops it.
    func update(fraction: Double, subtitle: String) {
        let subtitleChanged = subtitle != self.subtitle
        self.fraction = fraction
        self.subtitle = subtitle
        guard #available(iOS 26, *), let task = task as? BGContinuedProcessingTask else { return }
        task.progress.completedUnitCount = Int64(fraction * Double(task.progress.totalUnitCount))
        if subtitleChanged { task.updateTitle(task.title, subtitle: subtitle) }
    }

    func end(success: Bool = true) {
        task?.setTaskCompleted(success: success)
        task = nil
        requestID = nil
        if legacyID != .invalid {
            UIApplication.shared.endBackgroundTask(legacyID)
            legacyID = .invalid
        }
    }

    private func expire() {
        onExpiration?()
        end(success: false)
    }

    @available(iOS 26, *)
    private func submitContinued(title: String) -> Bool {
        let id = Self.identifierPrefix + UUID().uuidString
        // A handler per unique identifier: wildcard handlers were not always matched on early iOS 26.
        guard BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main,
                                              launchHandler: Self.launchHandler(holder: self, requestID: id)) else {
            return false
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
        request.strategy = .fail   // run now or fall back; a queued request could start long after
        do { try BGTaskScheduler.shared.submit(request) } catch { return false }
        requestID = id
        return true
    }

    private func attach(_ task: BGTask, requestID id: String) {
        guard #available(iOS 26, *), id == requestID, let task = task as? BGContinuedProcessingTask else {
            task.setTaskCompleted(success: true)   // processing already stopped before the launch
            return
        }
        self.task = task
        task.expirationHandler = Self.expirationHandler(holder: self)
        task.progress.totalUnitCount = 1000
        update(fraction: fraction, subtitle: subtitle)
        task.updateTitle(task.title, subtitle: subtitle)
    }

    // BackgroundTasks calls these off the main actor's executor: keep them nonisolated (Swift 6 traps
    // on MainActor-isolated closures invoked elsewhere).
    nonisolated private static func launchHandler(holder: BackgroundTaskHolder, requestID: String) -> @Sendable (BGTask) -> Void {
        { [weak holder] task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated { holder?.attach(task, requestID: requestID) }   // registered on `.main`
        }
    }

    nonisolated private static func expirationHandler(holder: BackgroundTaskHolder) -> @Sendable () -> Void {
        { [weak holder] in Task { @MainActor in holder?.expire() } }
    }
}

/// Thread-safe allow-list used in fixture mode. Disabled (allow everything) in normal use.
final class FixtureGuard: Sendable {
    let enabled: Bool
    private let allowed = OSAllocatedUnfairLockBox<Set<String>>([])

    init(enabled: Bool) { self.enabled = enabled }

    static var isRequestedByLaunchArguments: Bool {
        #if DEBUG
        ["RMFixtureMode", "RMRunFixtureSuite", "RMDolbyVisionProbe"].contains { UserDefaults.standard.bool(forKey: $0) }
        #else
        false
        #endif
    }

    func allows(_ id: String) -> Bool { !enabled || allowed.value.contains(id) }
    var allowedIdentifiers: Set<String> { allowed.value }
    func setAllowed(_ ids: Set<String>) { allowed.value = ids }
}
