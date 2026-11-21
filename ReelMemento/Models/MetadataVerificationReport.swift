import Foundation

enum MetadataField: String, Codable, CaseIterable, Sendable {
    case captureDate
    case captureUTCOffset
    case location
    case altitude
    case make
    case model
    case software
    case orientation
    case duration
    case resolution
    case videoCodec
    case frameRate
    case audioTracks
    case hdr
    case dolbyVision
    case luminance
    case timedMetadataTracks
    case playback
    case additionalMetadata
    // Photos-library level
    case photosCreationDate
    case photosLocation
    case photosFavorite
    case photosAlbums
    case photosMediaType

    var isLocationRelated: Bool {
        self == .location || self == .altitude || self == .photosLocation
    }
}

enum ComparisonStatus: String, Codable, Sendable {
    case preserved
    case changedAsExpected
    case missing
    case mismatched
    case unsupported
    case unverifiable
    case notPresentInSource

    /// Statuses that never count as a problem.
    var isAcceptable: Bool {
        switch self {
        case .preserved, .changedAsExpected, .notPresentInSource: true
        case .missing, .mismatched, .unsupported, .unverifiable: false
        }
    }
}

enum VerificationLevel: String, Codable, Sendable {
    case file          // original file → transcoded file
    case photosAsset   // original PHAsset → new PHAsset
    case importedFile  // original file → file re-read from the new PHAsset
}

struct MetadataComparisonResult: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(level.rawValue).\(field.rawValue).\(key ?? "")" }
    var level: VerificationLevel
    var field: MetadataField
    /// Metadata identifier for `.additionalMetadata` rows.
    var key: String?
    var required: Bool
    var status: ComparisonStatus
    var original: String?
    var converted: String?
    var detail: String?

    var isSensitive: Bool { field.isLocationRelated || (key?.localizedCaseInsensitiveContains("location") ?? false) }
}

/// What the writer did with each source metadata item.
struct MetadataWriteDecision: Codable, Hashable, Sendable {
    enum Disposition: String, Codable, Sendable {
        case written
        case intentionallyExcluded
        case incompatible
        case unavailableThroughPublicAPI
        case rejectedByWriter
    }
    var scope: String
    var identifier: String
    var disposition: Disposition
    var reason: String?
}

enum VerificationOutcome: String, Codable, Sendable {
    case passed
    case passedWithWarnings
    case failed
}

struct MetadataVerificationReport: Codable, Sendable {
    var jobID: UUID
    var createdAt: Date
    var profile: CompressionProfile
    var source: MetadataSnapshot
    var output: MetadataSnapshot?
    var results: [MetadataComparisonResult]
    var writeDecisions: [MetadataWriteDecision]
    /// `nil` until verification has actually been evaluated.
    var outcome: VerificationOutcome?
    var originalFileSize: Int64?
    var outputFileSize: Int64?

    /// `nil` when the output is not smaller — never report negative or fake savings.
    var bytesSaved: Int64? {
        guard let originalFileSize, let outputFileSize, outputFileSize < originalFileSize else { return nil }
        return originalFileSize - outputFileSize
    }

    /// output / original (e.g. 0.25 means the output is a quarter of the original size).
    var compressionRatio: Double? {
        guard let originalFileSize, let outputFileSize, originalFileSize > 0 else { return nil }
        return Double(outputFileSize) / Double(originalFileSize)
    }

    /// Sanitized copy for export: GPS values removed from snapshots and result rows.
    func sanitized() -> MetadataVerificationReport {
        var copy = self
        copy.source = source.sanitized()
        copy.output = output?.sanitized()
        copy.results = results.map { row in
            guard row.isSensitive else { return row }
            var r = row
            r.original = r.original.map { _ in "<present>" }
            r.converted = r.converted.map { _ in "<present>" }
            return r
        }
        return copy
    }

    func exportJSON(sanitize: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(sanitize ? sanitized() : self)
    }
}
