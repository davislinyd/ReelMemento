import Observation
import Photos

enum LibrarySort: String, CaseIterable, Identifiable, Codable {
    case newest, oldest, largest, smallest
    var id: String { rawValue }
}

enum LibraryFilter: String, CaseIterable, Identifiable, Codable {
    case all, uhd4K, fullHD, hdOrLower
    var id: String { rawValue }
}

enum LibraryDateRange: String, CaseIterable, Identifiable, Codable {
    case all, last30Days, last6Months, lastYear, olderThanOneYear, custom
    var id: String { rawValue }
}

enum LibrarySizeFilter: String, CaseIterable, Identifiable, Codable {
    case any, atLeast100MB, atLeast500MB, atLeast1GB, atLeast2GB
    var id: String { rawValue }

    var minimumBytes: Int64? {
        switch self {
        case .any: nil
        case .atLeast100MB: 100_000_000
        case .atLeast500MB: 500_000_000
        case .atLeast1GB: 1_000_000_000
        case .atLeast2GB: 2_000_000_000
        }
    }
}

enum LibraryCopyFilter: String, CaseIterable, Identifiable, Codable {
    case any, noCopy, allCopies, originalPresent, originalDeleted
    var id: String { rawValue }

    func matches(_ status: CopyStatus?) -> Bool {
        switch self {
        case .any: true
        // Neither a copy nor an original with one.
        case .noCopy: status == nil
        case .allCopies: if case .copy = status { true } else { false }
        // Both sides of each pair, so the original can be compared with its copy.
        case .originalPresent: status == .copy(.present) || status == .hasCopy
        case .originalDeleted: status == .copy(.deleted)
        }
    }
}

/// Sort and filter conditions of the Library. All filters apply together.
struct LibraryQuery: Equatable, Codable {
    var sort: LibrarySort = .newest
    var dateRange: LibraryDateRange = .all
    var customStart = Calendar.current.date(byAdding: .year, value: -1, to: .now) ?? .now
    var customEnd = Date.now
    var size: LibrarySizeFilter = .any
    var resolution: LibraryFilter = .all
    var copies: LibraryCopyFilter = .any

    var isFiltering: Bool { dateRange != .all || size != .any || resolution != .all || copies != .any }

    /// Videos whose size is not known yet are left out while a size filter is active.
    func apply(to assets: [VideoAsset], sizes: [String: VideoSizeInfo], copyStatus: [String: CopyStatus] = [:], now: Date = .now,
               calendar: Calendar = .current) -> [VideoAsset] {
        let dates = dateInterval(now: now, calendar: calendar)
        let filtered = assets.filter { asset in
            if let dates {
                guard let created = asset.creationDate, dates.lower.map({ created >= $0 }) ?? true,
                      dates.upper.map({ created < $0 }) ?? true else { return false }
            }
            if let minimum = size.minimumBytes {
                guard let bytes = sizes[asset.id]?.bytes, bytes >= minimum else { return false }
            }
            guard copies.matches(copyStatus[asset.id]) else { return false }
            switch resolution {
            case .all: return true
            case .uhd4K: return asset.resolutionClass == .uhd4K
            case .fullHD: return asset.resolutionClass == .fullHD
            case .hdOrLower: return asset.resolutionClass == .hd || asset.resolutionClass == .sd
            }
        }
        // Unknown dates and sizes always sort last; ties fall back to newest first.
        let byNewest: (VideoAsset, VideoAsset) -> Bool = {
            ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast)
        }
        switch sort {
        case .newest:
            return filtered.sorted(by: byNewest)
        case .oldest:
            return filtered.sorted { ($0.creationDate ?? .distantFuture) < ($1.creationDate ?? .distantFuture) }
        case .largest, .smallest:
            let largest = sort == .largest
            return filtered.sorted { a, b in
                switch (sizes[a.id]?.bytes, sizes[b.id]?.bytes) {
                case let (x?, y?) where x != y: return largest ? x > y : x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byNewest(a, b)
                }
            }
        }
    }

    /// Half-open creation-date interval; `nil` when no date filter applies.
    func dateInterval(now: Date, calendar: Calendar) -> (lower: Date?, upper: Date?)? {
        func ago(_ component: Calendar.Component, _ value: Int) -> Date? {
            calendar.date(byAdding: component, value: -value, to: now)
        }
        switch dateRange {
        case .all: return nil
        case .last30Days: return (ago(.day, 30), nil)
        case .last6Months: return (ago(.month, 6), nil)
        case .lastYear: return (ago(.year, 1), nil)
        case .olderThanOneYear: return (nil, ago(.year, 1))
        case .custom:
            let start = calendar.startOfDay(for: min(customStart, customEnd))
            let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(customStart, customEnd)))
            return (start, end)
        }
    }
}

@MainActor
@Observable
final class LibraryViewModel {
    private(set) var authorization: PHAuthorizationStatus
    private(set) var assets: [VideoAsset] = []
    /// Kept by AppSettings, which saves it when the user chose to remember it.
    var query: LibraryQuery {
        get { settings.libraryQuery }
        set { settings.libraryQuery = newValue }
    }

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored let sizeIndex: VideoSizeIndex
    @ObservationIgnored private let copyIndex: CopyIndex
    @ObservationIgnored private let fixtureGuard: FixtureGuard
    @ObservationIgnored private var observer: LibraryChangeObserver?
    @ObservationIgnored private var pendingReload: Task<Void, Never>?
    /// Access mode of the last refresh; nil until the first one.
    @ObservationIgnored private var refreshedLimited: Bool?

    init(settings: AppSettings, library: PhotoLibraryService, sizeIndex: VideoSizeIndex, copyIndex: CopyIndex, fixtureGuard: FixtureGuard) {
        self.settings = settings
        self.library = library
        self.sizeIndex = sizeIndex
        self.copyIndex = copyIndex
        self.fixtureGuard = fixtureGuard
        self.authorization = library.authorizationStatus()
    }

    var visibleAssets: [VideoAsset] { query.apply(to: assets, sizes: sizeIndex.sizes, copyStatus: copyIndex.status) }

    var large4KCount: Int { assets.filter { $0.resolutionClass == .uhd4K }.count }

    var canRead: Bool { authorization == .authorized || authorization == .limited }

    func requestAccess() async {
        authorization = await library.requestAuthorization()
        reload()
    }

    func onAppear() {
        authorization = library.authorizationStatus()
        if observer == nil, canRead {
            observer = LibraryChangeObserver { [weak self] in self?.scheduleReload() }
        }
        reload()
    }

    func reload() {
        guard canRead else { assets = []; return }
        let restrict = fixtureGuard.enabled ? fixtureGuard.allowedIdentifiers : nil
        let result = library.videoFetchResult(restrictTo: restrict)
        observer?.track(result)
        let fresh = library.videos(in: result)
        let limited = authorization == .limited
        // Refreshing unchanged videos would only cancel and restart the size and filename scans.
        guard fresh != assets || limited != refreshedLimited else { return }
        assets = fresh
        refreshedLimited = limited
        sizeIndex.refresh(assets)
        copyIndex.refresh(assets, limited: limited)
    }

    /// Coalesces bursts of changes (iCloud sync, an import, a saved copy) into one reload every 2 s at most.
    private func scheduleReload() {
        guard pendingReload == nil else { return }
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.pendingReload = nil
            self?.reload()
        }
    }
}

/// Bridges PHPhotoLibraryChangeObserver (an NSObject protocol) to a main-actor callback.
/// `@unchecked Sendable`: `result` is only accessed under `lock`.
final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let onChange: @MainActor () -> Void
    private let lock = NSLock()
    private var result: PHFetchResult<PHAsset>?

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    /// The Library's current fetch; changes outside it are ignored.
    func track(_ result: PHFetchResult<PHAsset>) {
        lock.withLock { self.result = result }
    }

    /// Photos reports every change (photos, iCloud sync, background analysis); only the listed videos matter.
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        let concernsVideos = lock.withLock {
            guard let result, let details = changeInstance.changeDetails(for: result) else { return false }
            self.result = details.fetchResultAfterChanges
            return true
        }
        if concernsVideos { Task { @MainActor in onChange() } }
    }
}
