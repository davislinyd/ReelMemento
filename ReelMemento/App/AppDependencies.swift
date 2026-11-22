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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let d = CompressionProfile.default
        resolution = defaults.string(forKey: "resolution").flatMap(ResolutionPreset.init) ?? d.resolution
        codec = defaults.string(forKey: "codec").flatMap(OutputCodec.init) ?? d.codec
        quality = defaults.string(forKey: "quality").flatMap(QualityLevel.init) ?? d.quality
        strictMode = defaults.object(forKey: "strictMode") as? Bool ?? d.strictMode
        preserveFavorite = defaults.object(forKey: "preserveFavorite") as? Bool ?? d.preserveFavorite
        preserveAlbums = defaults.object(forKey: "preserveAlbums") as? Bool ?? d.preserveAlbums
    }

    var profile: CompressionProfile {
        CompressionProfile(resolution: resolution, codec: codec, quality: quality, strictMode: strictMode,
                           preserveFavorite: preserveFavorite, preserveAlbums: preserveAlbums)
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
        var pipeline = ConversionPipeline()
        if fixtureGuard.enabled {
            pipeline.isSourceAllowed = { fixtureGuard.allows($0) }
        }
        let saver = VideoSaveService()
        let backgroundTask = BackgroundTaskHolder()
        self.settings = settings
        self.library = library
        // A simulated iCloud-only run must neither read nor overwrite real measured sizes.
        self.sizeIndex = VideoSizeIndex(library: library, cacheURL: PhotoLibraryService.simulatesICloudOnly
                                        ? nil : VideoSizeIndex.defaultCacheURL)
        self.fixtureGuard = fixtureGuard
        #if DEBUG
        // Load the allow-list before any view queries the library.
        if fixtureGuard.enabled { FixtureHarness.shared.loadManifest(into: fixtureGuard) }
        #endif
        let queue = ConversionQueue(
            pipeline: pipeline,
            store: JobStore(),
            duplicateCandidates: { saver.duplicateCandidates(sourceAssetID: $0, expectedDuration: $1) },
            lifecycle: QueueLifecycle(
                processingStarted: {
                    // Foreground processing is the reliable path: keep the screen awake and ask for
                    // the short extra time iOS grants when the user leaves the app.
                    UIApplication.shared.isIdleTimerDisabled = true
                    backgroundTask.begin()
                },
                processingStopped: {
                    UIApplication.shared.isIdleTimerDisabled = false
                    backgroundTask.end()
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

/// Wraps `beginBackgroundTask`: limited extra time, never unlimited encoding while suspended.
@MainActor
final class BackgroundTaskHolder {
    private var id: UIBackgroundTaskIdentifier = .invalid
    var onExpiration: (() -> Void)?

    func begin() {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "ReelMemento.conversion") { [weak self] in
            MainActor.assumeIsolated {
                self?.onExpiration?()
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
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
