import Foundation
import Observation
import Photos

/// Link from a compressed copy to the video it was made from. Kept separately from the job list,
/// which the user can clear, so the Library can still tell whether a copy's original exists.
struct CopyRecord: Codable, Hashable, Sendable {
    let outputAssetID: String
    let sourceAssetID: String
    let sourceFilename: String?
    let completedAt: Date
}

enum OriginalState: Sendable {
    case present
    case deleted
    /// Limited access hides it, or no record links this copy to an original.
    case unknown
}

enum CopyStatus: Equatable, Sendable {
    /// A compressed copy made by this app.
    case copy(OriginalState)
    /// An original that has a compressed copy in the Library.
    case hasCopy
}

/// Library badges for compressed copies and their originals. Read-only towards Photos.
@MainActor
@Observable
final class CopyIndex {
    /// Keyed by output asset identifier.
    private(set) var records: [String: CopyRecord]
    /// Keyed by Library asset identifier.
    private(set) var status: [String: CopyStatus] = [:]

    @ObservationIgnored private let url: URL?
    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored private var assetIDs: Set<String> = []
    @ObservationIgnored private var limited = false
    /// Assets whose filename was already checked this launch (filenames never change).
    @ObservationIgnored private var nameChecked: Set<String> = []
    @ObservationIgnored private var nameMatched: Set<String> = []
    @ObservationIgnored private var scan: Task<Void, Never>?

    init(library: PhotoLibraryService, url: URL? = CopyIndex.defaultURL) {
        self.library = library
        self.url = url
        self.records = url.map(Self.load) ?? [:]
    }

    nonisolated static var defaultURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent("copy_records.json")
    }

    /// Adds the link for a verified job. Safe to call repeatedly for the same job.
    func record(_ job: ConversionJob) {
        guard job.state == .completedVerified || job.state == .completedWithWarnings,
              let output = job.outputAssetID, records[output] == nil else { return }
        records[output] = CopyRecord(outputAssetID: output, sourceAssetID: job.sourceAssetID,
                                     sourceFilename: job.sourceFilename, completedAt: job.updatedAt)
        if let url { Self.save(records, to: url) }
        if !assetIDs.isEmpty { recompute() }
    }

    func refresh(_ assets: [VideoAsset], limited: Bool) {
        assetIDs = Set(assets.map(\.id))
        self.limited = limited
        recompute()
        scan?.cancel()
        let unchecked = assets.map(\.id).filter { records[$0] == nil && !nameChecked.contains($0) }
        guard !unchecked.isEmpty else { return }
        scan = Task {
            let matched = await Self.outputNamed(unchecked)
            guard !Task.isCancelled else { return }
            nameChecked.formUnion(unchecked)
            nameMatched.formUnion(matched)
            recompute()
        }
    }

    /// Compressed copies of `sourceID` that are in the Library, newest first.
    func copies(of sourceID: String) -> [CopyRecord] {
        records.values.filter { $0.sourceAssetID == sourceID && assetIDs.contains($0.outputAssetID) }
            .sorted { $0.completedAt > $1.completedAt }
    }

    private func recompute() {
        let sources = Set(records.values.filter { assetIDs.contains($0.outputAssetID) }.map(\.sourceAssetID))
        status = Self.statuses(assetIDs: assetIDs, records: records,
                               existingSources: library.existingIdentifiers(Array(sources)),
                               nameMatched: nameMatched, limited: limited)
    }

    /// Records win over filename matches, and being a copy wins over having one.
    nonisolated static func statuses(assetIDs: Set<String>, records: [String: CopyRecord], existingSources: Set<String>,
                                     nameMatched: Set<String>, limited: Bool) -> [String: CopyStatus] {
        var result: [String: CopyStatus] = [:]
        let linked = records.values.filter { assetIDs.contains($0.outputAssetID) }
        for record in linked where assetIDs.contains(record.sourceAssetID) {
            result[record.sourceAssetID] = .hasCopy
        }
        for id in nameMatched where assetIDs.contains(id) {
            result[id] = .copy(.unknown)
        }
        for record in linked {
            // With Limited access a missing original may just be unselected.
            let state: OriginalState = existingSources.contains(record.sourceAssetID) ? .present
                : (limited ? .unknown : .deleted)
            result[record.outputAssetID] = .copy(state)
        }
        return result
    }

    /// Assets named like this app's outputs. Runs off the main actor: resource lookups are slow
    /// for large libraries.
    private nonisolated static func outputNamed(_ ids: [String]) async -> Set<String> {
        var matched: Set<String> = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            let name = PHAssetResource.assetResources(for: asset).first { $0.type == .video }?.originalFilename
            if let name, VideoSaveService.isOutputFilename(name) { matched.insert(asset.localIdentifier) }
        }
        return matched
    }

    nonisolated static func load(_ url: URL) -> [String: CopyRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let list = try? decoder.decode([CopyRecord].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.outputAssetID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    nonisolated static func save(_ records: [String: CopyRecord], to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(records.values.sorted { $0.completedAt < $1.completedAt }) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
