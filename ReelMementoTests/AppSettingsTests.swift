import XCTest
@testable import ReelMemento

@MainActor
final class AppSettingsTests: XCTestCase {

    func testAppearanceDefaultsToSystemAndPersists() throws {
        let suite = "AppSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .system)
        AppSettings(defaults: defaults).appearance = .dark
        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .dark)
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "AppSettingsTests-\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    private var customQuery: LibraryQuery {
        var q = LibraryQuery()
        q.sort = .largest
        q.copies = .noCopy
        q.dateRange = .custom
        q.customStart = Date(timeIntervalSince1970: 1_600_000_000)
        q.customEnd = Date(timeIntervalSince1970: 1_700_000_000)
        return q
    }

    /// `LibraryQuery()` stamps its custom dates with `.now`, so compare the user-visible choices.
    private func assertIsDefault(_ q: LibraryQuery, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(q.sort, .newest, file: file, line: line)
        XCTAssertFalse(q.isFiltering, file: file, line: line)
    }

    func testLibraryQueryIsNotRememberedByDefault() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.rememberLibraryQuery)
        settings.libraryQuery = customQuery
        assertIsDefault(AppSettings(defaults: defaults).libraryQuery)
    }

    func testLibraryQueryPersistsWhenRemembered() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.rememberLibraryQuery = true
        settings.libraryQuery = customQuery
        XCTAssertEqual(AppSettings(defaults: defaults).libraryQuery, customQuery)
    }

    func testTurningRememberOffClearsSavedQuery() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.rememberLibraryQuery = true
        settings.libraryQuery = customQuery
        settings.rememberLibraryQuery = false
        XCTAssertNil(defaults.data(forKey: "libraryQuery"))
        assertIsDefault(AppSettings(defaults: defaults).libraryQuery)
    }

    func testTurningRememberOnSavesCurrentQuery() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.libraryQuery = customQuery
        settings.rememberLibraryQuery = true
        XCTAssertEqual(AppSettings(defaults: defaults).libraryQuery, customQuery)
    }
}
