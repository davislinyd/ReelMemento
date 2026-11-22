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

        let done = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Suite finished' OR label BEGINSWITH 'Suite refused'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 20 * 60), "fixture suite did not finish")
        XCTAssertTrue(done.label.hasPrefix("Suite finished"), done.label)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Device only (iOS 26+): the suite keeps compressing while another app is in front. Prints the
    /// times the app left and returned to the foreground; compare them with the job finish times in the
    /// copied-back Documents/fixture_suite_report.json (jobs finishing more than ~30 s after
    /// RM_BACKGROUND_AT prove more than the beginBackgroundTask grace period).
    func testFixtureSuiteContinuesInBackground() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Continued background processing needs a real device.")
        #else
        let app = XCUIApplication()
        app.launchArguments = ["-RMRunFixtureSuite", "YES"]
        app.launch()
        let started = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Running' OR label BEGINSWITH 'Suite refused'")).firstMatch
        XCTAssertTrue(started.waitForExistence(timeout: 5 * 60), "suite did not start")
        guard started.label.hasPrefix("Running") else { return XCTFail(started.label) }
        sleep(3)   // let the first job get going

        print("RM_BACKGROUND_AT: \(Date().timeIntervalSince1970)")
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
        sleep(20)
        let inBackground = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        inBackground.name = "while in background"
        inBackground.lifetime = .keepAlways
        add(inBackground)
        sleep(280)

        print("RM_FOREGROUND_AT: \(Date().timeIntervalSince1970)")
        app.activate()
        let done = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Suite finished' OR label BEGINSWITH 'Suite refused'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15 * 60), "fixture suite did not finish")
        XCTAssertTrue(done.label.hasPrefix("Suite finished"), done.label)
        XCTAssertFalse(app.buttons["resumeHeldJobs"].exists, "background work was stopped and jobs are paused")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
        #endif
    }

    /// Device only (Limited access): "Manage" opens the system picker instead of crashing. Never taps
    /// inside the picker, so the selection is not changed, and never takes a screenshot of the picker.
    func testManageLimitedAccessOpensPicker() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("The simulator suite uses Full Access, so the banner is not shown.")
        #else
        let app = XCUIApplication()
        app.launchArguments = ["-RMFixtureMode", "YES"]
        app.launch()
        let manage = app.buttons["manageLimitedAccess"]
        XCTAssertTrue(manage.waitForExistence(timeout: 15), "Limited access banner not shown")
        // Fixture mode: the Library lists only synthetic test videos, so this screenshot is safe.
        let banner = XCTAttachment(screenshot: app.screenshot())
        banner.name = "limited access banner"
        banner.lifetime = .keepAlways
        add(banner)
        manage.tap()
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "the app crashed after tapping Manage")
        // No screenshot: the picker shows the owner's whole photo library.
        app.terminate()
        #endif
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

    /// Read-only: opens the fixture tools in a NORMAL launch and taps "Find" (never "Delete").
    func testFindTestItemsWithoutManifest() throws {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons.element(boundBy: 3).tap()
        let link = app.buttons["fixtureToolsLink"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        link.tap()
        let find = app.buttons["findTestItems"]
        for _ in 0..<6 where !find.isHittable { app.swipeUp() }
        find.tap()
        let status = app.staticTexts["fixtureToolsStatus"]
        for _ in 0..<6 where !status.exists { app.swipeUp() }
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        print("RECOVERY_STATUS: \(status.label)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
