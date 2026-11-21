import XCTest
@testable import ReelMemento

final class MetadataNormalizerTests: XCTestCase {

    func testCaptureDateWithCompactOffset() throws {
        let parsed = try XCTUnwrap(MetadataNormalizer.parseCaptureDate("2025-08-15T14:30:00+0800"))
        XCTAssertEqual(parsed.utcOffsetSeconds, 8 * 3600)
        XCTAssertEqual(parsed.date, ISO8601DateFormatter().date(from: "2025-08-15T06:30:00Z"))
    }

    func testCaptureDateWithColonOffsetAndFraction() throws {
        let parsed = try XCTUnwrap(MetadataNormalizer.parseCaptureDate("2025-03-02T09:15:30.250-07:00"))
        XCTAssertEqual(parsed.utcOffsetSeconds, -7 * 3600)
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: "2025-03-02T16:15:30Z")).addingTimeInterval(0.25)
        XCTAssertEqual(parsed.date.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.0001)
    }

    func testSameInstantDifferentZonesNormalizeEqual() throws {
        let a = try XCTUnwrap(MetadataNormalizer.parseCaptureDate("2025-08-15T14:30:00+0800"))
        let b = try XCTUnwrap(MetadataNormalizer.parseCaptureDate("2025-08-15T06:30:00Z"))
        XCTAssertEqual(a.date, b.date)
        XCTAssertNotEqual(a.utcOffsetSeconds, b.utcOffsetSeconds, "offset is a separate fact")
    }

    func testDateWithoutTimeZoneIsNotGivenOne() {
        XCTAssertNil(MetadataNormalizer.parseCaptureDate("2025-08-15T14:30:00"), "must not invent a time zone")
    }

    func testGarbageDateRejected() {
        XCTAssertNil(MetadataNormalizer.parseCaptureDate("yesterday"))
    }

    func testISO6709DecimalWithAltitude() throws {
        let g = try XCTUnwrap(MetadataNormalizer.parseISO6709("+25.0330+121.5654+010.000/"))
        XCTAssertEqual(g.latitude, 25.0330, accuracy: 1e-9)
        XCTAssertEqual(g.longitude, 121.5654, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(g.altitude), 10.0, accuracy: 1e-9)
    }

    func testISO6709SouthWestWithoutAltitude() throws {
        let g = try XCTUnwrap(MetadataNormalizer.parseISO6709("-33.8688-070.5000/"))
        XCTAssertEqual(g.latitude, -33.8688, accuracy: 1e-9)
        XCTAssertEqual(g.longitude, -70.5, accuracy: 1e-9)
        XCTAssertNil(g.altitude)
    }

    func testISO6709DegreesMinutesSeconds() throws {
        // +40°20'00" , -074°30'00"
        let g = try XCTUnwrap(MetadataNormalizer.parseISO6709("+402000-0743000/"))
        XCTAssertEqual(g.latitude, 40 + 20.0 / 60, accuracy: 1e-9)
        XCTAssertEqual(g.longitude, -(74 + 30.0 / 60), accuracy: 1e-9)
    }

    func testISO6709OutOfRangeRejected() {
        XCTAssertNil(MetadataNormalizer.parseISO6709("+95.0000+010.0000/"))
    }

    func testStringNormalizationTrimsNulAndNFC() {
        XCTAssertEqual(MetadataNormalizer.normalizeString(" Apple\u{0}\u{0} "), "Apple")
        XCTAssertEqual(MetadataNormalizer.normalizeString("e\u{301}"), "\u{e9}")
        XCTAssertNil(MetadataNormalizer.normalizeString("  "))
    }

    func testRotationFromTransforms() {
        XCTAssertEqual(MetadataNormalizer.rotationDegrees(.identity), 0)
        XCTAssertEqual(MetadataNormalizer.rotationDegrees(.init(a: 0, b: 1, c: -1, d: 0, tx: 2160, ty: 0)), 90)
        XCTAssertEqual(MetadataNormalizer.rotationDegrees(.init(a: -1, b: 0, c: 0, d: -1, tx: 3840, ty: 2160)), 180)
        XCTAssertEqual(MetadataNormalizer.rotationDegrees(.init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 3840)), 270)
    }

    func testUTCOffsetFormatting() {
        XCTAssertEqual(MetadataNormalizer.formatUTCOffset(8 * 3600), "+08:00")
        XCTAssertEqual(MetadataNormalizer.formatUTCOffset(-(9 * 3600 + 30 * 60)), "-09:30")
    }
}
