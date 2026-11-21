import Foundation

/// Decides which comparison rows are required and how a set of results maps to an outcome.
struct MetadataPreservationPolicy: Codable, Hashable, Sendable {
    var strictMode: Bool

    /// Required in Strict Mode (prompt §3.2).
    static let strictRequiredFields: Set<MetadataField> = [
        .captureDate, .location, .make, .model, .duration,
        .photosCreationDate, .photosLocation, .photosMediaType,
    ]
    /// Fatal in every mode: audio loss (§5.5), an undecodable or wrongly oriented output, and an
    /// output whose codec/resolution differs from what the user selected (§5.3: never silently switch).
    /// HDR is always required: an HDR source must never be silently delivered as SDR.
    static let alwaysRequiredFields: Set<MetadataField> = [.audioTracks, .playback, .orientation, .videoCodec, .resolution, .hdr]

    func isRequired(_ field: MetadataField) -> Bool {
        if Self.alwaysRequiredFields.contains(field) { return true }
        return strictMode && Self.strictRequiredFields.contains(field)
    }

    /// Strict Mode fails if any required row is not acceptable.
    /// Non-strict mode only fails on always-required rows; other problems become warnings.
    func evaluate(_ results: [MetadataComparisonResult]) -> VerificationOutcome {
        if results.contains(where: { $0.required && !$0.status.isAcceptable }) {
            return .failed
        }
        if results.contains(where: { !$0.status.isAcceptable }) {
            return .passedWithWarnings
        }
        return .passed
    }
}
