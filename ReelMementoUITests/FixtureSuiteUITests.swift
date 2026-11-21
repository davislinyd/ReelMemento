import XCTest

/// Drives the DEBUG fixture suite (synthetic videos only) end to end.
///
/// Simulator: taps "Allow Full Access" (the simulator library holds no personal media).
/// Real device: does NOT tap anything — the developer must choose "Limit Access…" and select
/// nothing, so iOS only exposes assets created by the app itself.
final class FixtureSuiteUITests: XCTestCase {

    func testRunFixtureSuite() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RMRunFixtureSuite", "YES"]
        // TEST_RUNNER_RM_ADOPT_CLIP=1: also process the developer's ~10 s throwaway HDR test clip.
        if ProcessInfo.processInfo.environment["RM_ADOPT_CLIP"] != nil { app.launchArguments += ["-RMAdoptTestClip", "YES"] }
        app.launch()

        #if targetEnvironment(simulator)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow Full Access"]
        if allow.waitForExistence(timeout: 15) { allow.tap() }
        #endif

        let done = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Suite finished'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 20 * 60), "fixture suite did not finish")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Step 2 experiment on the developer's test clip; writes Documents/dv_probe_report.json, no Photos writes.
    func testDolbyVisionProbe() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-RMDolbyVisionProbe", "YES"]
        app.launch()
        let done = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Probe finished'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10 * 60), "probe did not finish")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
