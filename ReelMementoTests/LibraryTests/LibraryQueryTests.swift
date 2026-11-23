import XCTest
@testable import ReelMemento

/// Synthetic `VideoAsset` values only; no Photos library access.
final class LibraryQueryTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Taipei")!
        return c
    }()
    private lazy var now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 12))!

    private func daysAgo(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: now)! }

    private func video(_ id: String, daysAgo days: Int?, width: Int = 3840, height: Int = 2160,
                       duration: TimeInterval = 60) -> VideoAsset {
        VideoAsset(id: id, creationDate: days.map(daysAgo), duration: duration, pixelWidth: width, pixelHeight: height)
    }

    private func size(_ bytes: Int64, estimate: Bool = false) -> VideoSizeInfo {
        VideoSizeInfo(bytes: bytes, isEstimate: estimate, modificationDate: nil)
    }

    private func ids(_ assets: [VideoAsset]) -> [String] { assets.map(\.id) }

    func testDateAndSizeFiltersApplyTogether() {
        let assets = [video("recentBig", daysAgo: 10), video("recentSmall", daysAgo: 20),
                      video("oldBig", daysAgo: 400), video("noDate", daysAgo: nil)]
        let sizes = ["recentBig": size(1_500_000_000), "recentSmall": size(300_000_000),
                     "oldBig": size(3_000_000_000), "noDate": size(5_000_000_000)]
        var q = LibraryQuery()
        q.dateRange = .lastYear
        q.size = .atLeast1GB
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["recentBig"])

        q.dateRange = .olderThanOneYear
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["oldBig"])

        q.dateRange = .all
        XCTAssertEqual(Set(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar))),
                       ["recentBig", "oldBig", "noDate"])
    }

    func testUnknownSizeIsExcludedOnlyWhileSizeFilterIsActive() {
        let assets = [video("measured", daysAgo: 1), video("unknown", daysAgo: 2)]
        let sizes = ["measured": size(2_000_000_000)]
        var q = LibraryQuery()
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["measured", "unknown"])
        q.size = .atLeast100MB
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["measured"])
    }

    func testEstimatedSizesTakePartInFiltering() {
        let assets = [video("icloud", daysAgo: 1)]
        var q = LibraryQuery()
        q.size = .atLeast1GB
        XCTAssertEqual(ids(q.apply(to: assets, sizes: ["icloud": size(1_200_000_000, estimate: true)],
                                   now: now, calendar: calendar)), ["icloud"])
    }

    func testCustomRangeIncludesWholeEndDayAndAcceptsSwappedBounds() {
        let start = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let endDayEvening = calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 23, minute: 59))!
        let nextDay = calendar.date(from: DateComponents(year: 2026, month: 2, day: 1))!
        let assets = [VideoAsset(id: "first", creationDate: start, duration: 1, pixelWidth: 1920, pixelHeight: 1080),
                      VideoAsset(id: "last", creationDate: endDayEvening, duration: 1, pixelWidth: 1920, pixelHeight: 1080),
                      VideoAsset(id: "after", creationDate: nextDay, duration: 1, pixelWidth: 1920, pixelHeight: 1080)]
        var q = LibraryQuery()
        q.dateRange = .custom
        q.customStart = calendar.date(byAdding: .hour, value: 15, to: start)!
        q.customEnd = calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 8))!
        XCTAssertEqual(Set(ids(q.apply(to: assets, sizes: [:], now: now, calendar: calendar))), ["first", "last"])
        swap(&q.customStart, &q.customEnd)
        XCTAssertEqual(Set(ids(q.apply(to: assets, sizes: [:], now: now, calendar: calendar))), ["first", "last"])
    }

    func testCompressedCopyFilter() {
        let assets = [video("present", daysAgo: 1), video("deleted", daysAgo: 2), video("unknown", daysAgo: 3),
                      video("original", daysAgo: 4), video("plain", daysAgo: 5)]
        let status: [String: CopyStatus] = ["present": .copy(.present), "deleted": .copy(.deleted),
                                            "unknown": .copy(.unknown), "original": .hasCopy]
        var q = LibraryQuery()
        XCTAssertFalse(q.isFiltering)
        XCTAssertEqual(q.apply(to: assets, sizes: [:], copyStatus: status, now: now, calendar: calendar).count, 5)
        q.copies = .allCopies
        XCTAssertTrue(q.isFiltering)
        XCTAssertEqual(ids(q.apply(to: assets, sizes: [:], copyStatus: status, now: now, calendar: calendar)),
                       ["present", "deleted", "unknown"])
        q.copies = .originalPresent
        XCTAssertEqual(ids(q.apply(to: assets, sizes: [:], copyStatus: status, now: now, calendar: calendar)),
                       ["present", "original"])
        q.copies = .originalDeleted
        XCTAssertEqual(ids(q.apply(to: assets, sizes: [:], copyStatus: status, now: now, calendar: calendar)), ["deleted"])
        q.copies = .noCopy
        XCTAssertEqual(ids(q.apply(to: assets, sizes: [:], copyStatus: status, now: now, calendar: calendar)), ["plain"])
    }

    func testSorting() {
        let assets = [video("a", daysAgo: 3), video("b", daysAgo: 1), video("c", daysAgo: 2), video("d", daysAgo: nil)]
        let sizes = ["a": size(500), "b": size(100), "c": size(900)]
        var q = LibraryQuery()
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["b", "c", "a", "d"])
        q.sort = .oldest
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["a", "c", "b", "d"])
        q.sort = .largest
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["c", "a", "b", "d"])
        q.sort = .smallest
        XCTAssertEqual(ids(q.apply(to: assets, sizes: sizes, now: now, calendar: calendar)), ["b", "a", "c", "d"])
    }

    func testResolutionFilterStillCombines() {
        let assets = [video("uhd", daysAgo: 1), video("hd", daysAgo: 1, width: 1280, height: 720)]
        var q = LibraryQuery()
        q.resolution = .hdOrLower
        q.dateRange = .last30Days
        XCTAssertEqual(ids(q.apply(to: assets, sizes: [:], now: now, calendar: calendar)), ["hd"])
    }

    func testSizeEstimateUsesResolutionAndDuration() {
        XCTAssertEqual(VideoSizeIndex.estimate(video("4k", daysAgo: 1, duration: 120)), 340_000_000)
        XCTAssertEqual(VideoSizeIndex.estimate(video("1080", daysAgo: 1, width: 1080, height: 1920, duration: 60)), 60_000_000)
    }

    func testMeasurementInvalidation() {
        let modified = Date(timeIntervalSince1970: 1_000)
        let asset = VideoAsset(id: "x", creationDate: nil, modificationDate: modified, duration: 1, pixelWidth: 1, pixelHeight: 1)
        let measured = VideoSizeInfo(bytes: 1, isEstimate: false, modificationDate: modified)
        XCTAssertTrue(VideoSizeIndex.needsMeasurement(nil, for: asset))
        XCTAssertFalse(VideoSizeIndex.needsMeasurement(measured, for: asset))
        var changed = measured
        changed.modificationDate = Date(timeIntervalSince1970: 2_000)
        XCTAssertTrue(VideoSizeIndex.needsMeasurement(changed, for: asset))
        // An unchanged video keeps its estimate; it is not re-measured on every launch.
        var estimate = measured
        estimate.isEstimate = true
        XCTAssertFalse(VideoSizeIndex.needsMeasurement(estimate, for: asset))
        estimate.modificationDate = nil
        XCTAssertTrue(VideoSizeIndex.needsMeasurement(estimate, for: asset))
    }

    func testSizeCacheRoundTrip() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("video_sizes.json")
        let sizes = ["a": VideoSizeInfo(bytes: 42, isEstimate: true, modificationDate: Date(timeIntervalSince1970: 7))]
        VideoSizeIndex.saveCache(sizes, to: url)
        XCTAssertEqual(VideoSizeIndex.loadCache(url), sizes)
        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(VideoSizeIndex.loadCache(url), [:])
    }

    @MainActor
    func testRecordedRealSizeReplacesEstimateAndPersists() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("video_sizes.json")
        let modified = Date(timeIntervalSince1970: 7)
        VideoSizeIndex.saveCache(["a": VideoSizeInfo(bytes: 42, isEstimate: true, modificationDate: modified)], to: url)
        let index = VideoSizeIndex(library: PhotoLibraryService(), cacheURL: url)
        index.recordMeasured(100, for: "a")
        index.recordMeasured(5, for: "unknown")
        let expected = ["a": VideoSizeInfo(bytes: 100, isEstimate: false, modificationDate: modified)]
        XCTAssertEqual(index.sizes, expected)
        XCTAssertEqual(VideoSizeIndex.loadCache(url), expected)
    }

    func testEstimatedSizeIsMarked() {
        XCTAssertEqual(Formatters.size(size(1_000_000_000, estimate: true))?.first, "≈")
        XCTAssertNotEqual(Formatters.size(size(1_000_000_000))?.first, "≈")
        XCTAssertNil(Formatters.size(nil))
    }
}
