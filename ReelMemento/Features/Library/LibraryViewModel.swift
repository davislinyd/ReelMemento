import Observation
import Photos

enum LibrarySort: String, CaseIterable, Identifiable {
    case newest, oldest
    var id: String { rawValue }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, uhd4K, fullHD, hdOrLower
    var id: String { rawValue }
}

@MainActor
@Observable
final class LibraryViewModel {
    private(set) var authorization: PHAuthorizationStatus
    private(set) var assets: [VideoAsset] = []
    var sort: LibrarySort = .newest { didSet { reload() } }
    var filter: LibraryFilter = .all

    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored private let fixtureGuard: FixtureGuard
    @ObservationIgnored private var observer: LibraryChangeObserver?

    init(library: PhotoLibraryService, fixtureGuard: FixtureGuard) {
        self.library = library
        self.fixtureGuard = fixtureGuard
        self.authorization = library.authorizationStatus()
    }

    var visibleAssets: [VideoAsset] {
        switch filter {
        case .all: assets
        case .uhd4K: assets.filter { $0.resolutionClass == .uhd4K }
        case .fullHD: assets.filter { $0.resolutionClass == .fullHD }
        case .hdOrLower: assets.filter { $0.resolutionClass == .hd || $0.resolutionClass == .sd }
        }
    }

    var large4KCount: Int { assets.filter { $0.resolutionClass == .uhd4K }.count }

    var canRead: Bool { authorization == .authorized || authorization == .limited }

    func requestAccess() async {
        authorization = await library.requestAuthorization()
        reload()
    }

    func onAppear() {
        authorization = library.authorizationStatus()
        if observer == nil, canRead {
            observer = LibraryChangeObserver { [weak self] in self?.reload() }
        }
        reload()
    }

    func reload() {
        guard canRead else { assets = []; return }
        let restrict = fixtureGuard.enabled ? fixtureGuard.allowedIdentifiers : nil
        assets = library.fetchVideos(newestFirst: sort == .newest, restrictTo: restrict)
    }
}

/// Bridges PHPhotoLibraryChangeObserver (an NSObject protocol) to a main-actor callback.
final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in onChange() }
    }
}
