import XCTest
@testable import ReelMemento

final class ResourceUsageTests: XCTestCase {

    func testReportsMemoryAndFractionsInRange() throws {
        let usage = try XCTUnwrap(ResourceUsage.current())
        XCTAssertGreaterThan(usage.memoryBytes, 0)
        XCTAssertGreaterThan(usage.memory, 0)
        XCTAssertLessThanOrEqual(usage.memory, 1)
        XCTAssertGreaterThanOrEqual(usage.cpu, 0)
        XCTAssertLessThanOrEqual(usage.cpu, 1)
    }

    func testReportsCPUWhileBusy() throws {
        let stop = Date().addingTimeInterval(1)
        let busy = Thread {
            var x = 0.0
            while Date() < stop { x += sin(x) }
            _ = x
        }
        busy.start()
        Thread.sleep(forTimeInterval: 0.5)
        let usage = try XCTUnwrap(ResourceUsage.current())
        XCTAssertGreaterThan(usage.cpu, 0)
        while !busy.isFinished { Thread.sleep(forTimeInterval: 0.05) }
    }
}
