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
}
