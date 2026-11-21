import Foundation

/// Explicit comparison tolerances. Kept deliberately tight; each has a documented reason.
struct MetadataTolerances: Codable, Hashable, Sendable {
    /// Capture date strings are copied verbatim, so the absolute time must match to the millisecond.
    var captureDateSeconds: Double = 0.001
    /// PHAsset.creationDate is set from the source PHAsset value (Double seconds); allow 1 ms rounding.
    var photosDateSeconds: Double = 0.001
    /// ~1.1 m at the equator. iPhone ISO 6709 strings carry 4 decimals (~11 m), so a verbatim copy
    /// is exact; this only absorbs floating-point noise from CLLocation round-trips.
    var coordinateDegrees: Double = 0.00001
    var altitudeMeters: Double = 0.01
    /// Re-muxing can shift the end time by audio priming / the last frame duration. One frame of the
    /// source (falls back to 1/30 s) is the maximum accepted drift.
    var durationFrames: Double = 1.0
    var frameRateFPS: Double = 0.5

    static let standard = MetadataTolerances()
}

enum MetadataNormalizer {

    // MARK: Strings

    /// Trims whitespace and trailing NULs (some writers pad strings) and applies Unicode NFC.
    static func normalizeString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{0}")))
            .precomposedStringWithCanonicalMapping
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Dates

    // Computed: Regex is not Sendable, so it cannot be a stored static.
    private static var dateRegex: Regex<(Substring, Substring, Substring, Substring, Substring, Substring, Substring, Substring?, Substring?)> { /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})?$/ }

    /// Parses a QuickTime / ISO 8601 capture date string.
    /// - Returns: the absolute date and the UTC offset *only if the string recorded one*.
    ///   Strings without an offset return `nil` because the absolute instant would be a guess.
    static func parseCaptureDate(_ raw: String) -> (date: Date, utcOffsetSeconds: Int?)? {
        guard let s = normalizeString(raw), let m = try? dateRegex.wholeMatch(in: s) else { return nil }
        guard let zone = m.8 else { return nil }   // no time zone recorded → do not invent one
        let offset: Int
        if zone == "Z" {
            offset = 0
        } else {
            let sign = zone.first == "-" ? -1 : 1
            let digits = zone.dropFirst().filter(\.isNumber)
            guard digits.count == 4, let hh = Int(digits.prefix(2)), let mm = Int(digits.suffix(2)) else { return nil }
            offset = sign * (hh * 3600 + mm * 60)
        }
        var comps = DateComponents()
        comps.year = Int(m.1); comps.month = Int(m.2); comps.day = Int(m.3)
        comps.hour = Int(m.4); comps.minute = Int(m.5); comps.second = Int(m.6)
        guard let tz = TimeZone(secondsFromGMT: offset) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        guard var date = cal.date(from: comps) else { return nil }
        if let frac = m.7, let f = Double("0" + frac) { date.addTimeInterval(f) }
        // The string carried an explicit offset; "Z" is reported as offset 0 (explicitly UTC).
        return (date, offset)
    }

    static func formatUTCOffset(_ seconds: Int) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let a = abs(seconds)
        return String(format: "%@%02d:%02d", sign, a / 3600, (a % 3600) / 60)
    }

    // MARK: ISO 6709

    private static var isoRegex: Regex<(Substring, Substring, Substring, Substring?, Substring?)> { /^([+-][0-9.]+)([+-][0-9.]+)([+-][0-9.]+)?(CRS[^\/]*)?\/?$/ }

    /// Parses ISO 6709 strings such as "+25.0330+121.5654+010.000/".
    /// Supports decimal degrees and the DDMM(.mm) / DDMMSS(.ss) forms.
    static func parseISO6709(_ raw: String) -> GeoLocation? {
        guard let s = normalizeString(raw), let m = try? isoRegex.wholeMatch(in: s) else { return nil }
        guard let lat = parseAngle(String(m.1), degreeDigits: 2),
              let lon = parseAngle(String(m.2), degreeDigits: 3),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        let alt = m.3.flatMap { Double($0) }
        return GeoLocation(latitude: lat, longitude: lon, altitude: alt, rawISO6709: s)
    }

    private static func parseAngle(_ s: String, degreeDigits: Int) -> Double? {
        let sign: Double = s.hasPrefix("-") ? -1 : 1
        let body = s.dropFirst()
        let intPart = body.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
        let fracPart = body.contains(".") ? "." + (body.split(separator: ".", maxSplits: 1).last ?? "") : ""
        guard let whole = Double(body) else { return nil }
        switch intPart.count {
        case degreeDigits:
            return sign * whole
        case degreeDigits + 2:   // DDMM.mm
            guard let deg = Double(intPart.prefix(degreeDigits)),
                  let min = Double(intPart.suffix(2) + fracPart) else { return nil }
            return sign * (deg + min / 60)
        case degreeDigits + 4:   // DDMMSS.ss
            guard let deg = Double(intPart.prefix(degreeDigits)),
                  let min = Double(intPart.dropFirst(degreeDigits).prefix(2)),
                  let sec = Double(intPart.suffix(2) + fracPart) else { return nil }
            return sign * (deg + min / 60 + sec / 3600)
        default:
            return nil
        }
    }

    // MARK: Orientation

    /// Clockwise display rotation in degrees (0/90/180/270) derived from a track transform.
    static func rotationDegrees(_ t: AffineTransformValue) -> Int {
        let radians = atan2(t.b, t.a)
        var degrees = Int((radians * 180 / .pi).rounded())
        degrees = ((degrees % 360) + 360) % 360
        // Snap to the nearest right angle; non-right-angle transforms are not produced by cameras.
        return (Int((Double(degrees) / 90).rounded()) * 90) % 360
    }

    static func isMirrored(_ t: AffineTransformValue) -> Bool {
        (t.a * t.d - t.b * t.c) < 0
    }
}
