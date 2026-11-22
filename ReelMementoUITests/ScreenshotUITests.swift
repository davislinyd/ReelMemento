import XCTest

/// Captures every main screen for Light/Dark and language review. Runs in fixture mode, so only
/// synthetic test videos are visible. Set TEST_RUNNER_RM_LANG=zh-Hant for Traditional Chinese.
final class ScreenshotUITests: XCTestCase {

    func testCaptureScreens() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RMFixtureMode", "YES"]
        if let lang = ProcessInfo.processInfo.environment["RM_LANG"] {
            app.launchArguments += ["-AppleLanguages", "(\(lang))", "-AppleLocale", lang == "zh-Hant" ? "zh_TW" : "en_US"]
        }
        // TEST_RUNNER_RM_ARGS="-quality compact": extra launch arguments, e.g. to show other settings.
        if let extra = ProcessInfo.processInfo.environment["RM_ARGS"] {
            app.launchArguments += extra.split(separator: " ").map(String.init)
        }
        app.launch()
        let tabs = app.tabBars.buttons
        XCTAssertTrue(tabs.element(boundBy: 0).waitForExistence(timeout: 10))

        snap(app, "1-Library")
        let cell = app.descendants(matching: .any).matching(identifier: "videoCell").firstMatch
        if cell.waitForExistence(timeout: 5) {
            cell.tap()
            sleep(2)
            snap(app, "2-Details")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        // Select two videos so the Compress tab and its confirmation show real content.
        app.buttons["selectButton"].tap()
        let cells = app.descendants(matching: .any).matching(identifier: "videoCell")
        for i in 0..<min(2, cells.count) { cells.element(boundBy: i).tap() }
        snap(app, "1b-Library-selected")
        tabs.element(boundBy: 1).tap(); snap(app, "3-Compress")
        let start = app.buttons["startCompression"]
        for _ in 0..<4 where !start.isHittable { app.swipeUp() }
        if start.isHittable {
            start.tap()
            sleep(1)
            snap(app, "3b-Confirm")
            app.swipeUp(); app.swipeUp()
            snap(app, "3c-Confirm-videos")
            app.buttons["cancelConfirmation"].tap()
        }
        tabs.element(boundBy: 2).tap(); snap(app, "4-Activity")
        let job = app.descendants(matching: .any).matching(identifier: "finishedJob-completedVerified").firstMatch
        if job.waitForExistence(timeout: 5) {
            job.tap()
            sleep(1)
            snap(app, "5-Report")
            app.swipeUp()
            snap(app, "6-Report-scrolled")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        tabs.element(boundBy: 3).tap(); snap(app, "7-Settings")

        // "Deselect All" in the Library clears the selection everywhere.
        tabs.element(boundBy: 0).tap()
        let deselect = app.buttons["deselectAll"]
        XCTAssertTrue(deselect.waitForExistence(timeout: 5))
        deselect.tap()
        XCTAssertTrue(deselect.waitForNonExistence(timeout: 5))
        tabs.element(boundBy: 1).tap()
        XCTAssertFalse(app.buttons["startCompression"].exists, "the Compress tab still has a selection")
    }

    /// The Settings link opens the iOS Settings app.
    func testOpenIOSSettings() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RMFixtureMode", "YES"]
        app.launch()
        let tabs = app.tabBars.buttons
        XCTAssertTrue(tabs.element(boundBy: 3).waitForExistence(timeout: 10))
        tabs.element(boundBy: 3).tap()
        // Form rows below the fold are created lazily.
        let link = app.descendants(matching: .any).matching(identifier: "openIOSSettings").firstMatch
        for _ in 0..<5 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable)
        link.tap()
        let settingsApp = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settingsApp.wait(for: .runningForeground, timeout: 10))
        snap(settingsApp, "8-iOS-Settings")
    }

    private func snap(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
