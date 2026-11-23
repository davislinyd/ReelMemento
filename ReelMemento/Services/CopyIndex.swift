import Foundation
import Observation
import Photos

/// Link from a compressed copy to the video it was made from. Kept separately from the job list,
/// which the user can clear, so the Library can still tell whether a copy's original exists.
struct CopyRecord: Codable, Hashable, Sendable {
    let outputAssetID: String
    let sourceAssetID: String
    let sourceFilename: String?
    /// Unknown for links inferred from the filename and capture date.
    let completedAt: Date?
    /// Linked by filename and capture date because no job recorded the copy.
    var inferred: Bool?
}

/// Filename scan results, kept in Caches so each video is read once, not once per launch.
struct NameScan: Codable, Equatable, Sendable {
    /// Assets whose filename was checked (filenames never change).
    var checked: Set<String> = []
    /// Checked assets named like this app's outputs.
    var matched: Set<String> = []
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

/// What a Library delete removes. Only copies, and originals that keep at least one copy, qualify.
struct DeletionPlan: Equatable, Sendable {
    var copies: [String] = []
    var originals: [String] = []
    /// Copies whose original is deleted or can't be checked: possibly the only version left.
    var lastVersionCopies = 0
    /// Originals kept because all their copies are selected too.
    var keptOriginals = 0
    /// Selected videos that are neither copies nor originals with a copy.
    var ineligible = 0
    var ids: [String] { copies + originals }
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
    @ObservationIgnored private let scanURL: URL?
    @ObservationIgnored private let library: PhotoLibraryService
    @ObservationIgnored private var assetIDs: Set<String> = []
    @ObservationIgnored private var limited = false
    @ObservationIgnored private var nameScan: NameScan
    @ObservationIgnored private var scan: Task<Void, Never>?

    init(library: PhotoLibraryService, url: URL? = CopyIndex.defaultURL, scanURL: URL? = CopyIndex.defaultScanURL) {
        self.library = library
        self.url = url
        self.scanURL = scanURL
        self.records = url.map(Self.load) ?? [:]
        self.nameScan = scanURL.map(Self.loadScan) ?? NameScan()
    }

    nonisolated static var defaultScanURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("copy_name_scan.json")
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
        let unchecked = assets.map(\.id).filter { records[$0] == nil && !nameScan.checked.contains($0) }
        guard !unchecked.isEmpty else { return }
        scan = Task {
            // A cancelled scan still keeps what it checked, so the next one continues instead of restarting.
            let found = await Self.scanNames(unchecked)
            guard !found.checked.isEmpty else { return }
            nameScan.checked.formUnion(found.checked)
            nameScan.matched.formUnion(found.matched)
            if let scanURL { Self.saveScan(nameScan, to: scanURL) }
            let links = found.links.filter { records[$0.outputAssetID] == nil }
            for link in links { records[link.outputAssetID] = link }
            if !links.isEmpty, let url { Self.save(records, to: url) }
            recompute()
        }
    }

    /// Compressed copies of `sourceID` that are in the Library, newest first.
    func copies(of sourceID: String) -> [CopyRecord] {
        records.values.filter { $0.sourceAssetID == sourceID && assetIDs.contains($0.outputAssetID) }
            .sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
    }

    func deletionPlan(for selection: Set<String>) -> DeletionPlan {
        var copiesBySource: [String: Set<String>] = [:]
        for record in records.values where assetIDs.contains(record.outputAssetID) {
            copiesBySource[record.sourceAssetID, default: []].insert(record.outputAssetID)
        }
        return Self.deletionPlan(selection: selection, status: status, copiesBySource: copiesBySource)
    }

    /// An original qualifies only while one of its copies stays, so a delete never removes every version.
    nonisolated static func deletionPlan(selection: Set<String>, status: [String: CopyStatus],
                                         copiesBySource: [String: Set<String>]) -> DeletionPlan {
        var plan = DeletionPlan()
        for id in selection.sorted() {
            switch status[id] {
            case .copy(let original):
                plan.copies.append(id)
                if original != .present { plan.lastVersionCopies += 1 }
            case .hasCopy:
                if copiesBySource[id, default: []].isSubset(of: selection) {
                    plan.keptOriginals += 1
                } else {
                    plan.originals.append(id)
                }
            case nil:
                plan.ineligible += 1
            }
        }
        return plan
    }

    private func recompute() {
        let sources = Set(records.values.filter { assetIDs.contains($0.outputAssetID) }.map(\.sourceAssetID))
        status = Self.statuses(assetIDs: assetIDs, records: records,
                               existingSources: library.existingIdentifiers(Array(sources)),
                               nameMatched: nameScan.matched, limited: limited)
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

    /// Assets named like this app's outputs, and links to their originals where one can be found.
    /// Runs off the main actor: resource lookups are slow for large libraries. Read-only. When cancelled,
    /// returns the assets checked so far.
    private nonisolated static func scanNames(_ ids: [String]) async -> (checked: Set<String>, matched: Set<String>, links: [CopyRecord]) {
        var checked: Set<String> = []
        var matched: Set<String> = []
        var links: [CopyRecord] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            checked.insert(asset.localIdentifier)
            guard let name = originalFilename(asset), VideoSaveService.isOutputFilename(name) else { return }
            matched.insert(asset.localIdentifier)
            guard let date = asset.creationDate,
                  let source = inferSource(copyName: name, copyDate: date,
                                           candidates: videos(capturedAt: date, excluding: asset.localIdentifier))
            else { return }
            links.append(CopyRecord(outputAssetID: asset.localIdentifier, sourceAssetID: source.id,
                                    sourceFilename: source.filename, completedAt: nil, inferred: true))
        }
        return (checked, matched, links)
    }

    /// A copy keeps its original's capture date and base name (`VideoSaveService.save`,
    /// `outputFilename`). Links only when exactly one non-copy video matches both.
    nonisolated static func inferSource(copyName: String, copyDate: Date,
                                        candidates: [(id: String, filename: String, date: Date)]) -> (id: String, filename: String)? {
        guard let base = VideoSaveService.sourceBaseName(ofOutput: copyName)?.lowercased(), !base.isEmpty else { return nil }
        let matches = candidates.filter {
            $0.date == copyDate && !VideoSaveService.isOutputFilename($0.filename)
                && ($0.filename as NSString).deletingPathExtension.lowercased() == base
        }
        guard matches.count == 1 else { return nil }
        return (matches[0].id, matches[0].filename)
    }

    private nonisolated static func originalFilename(_ asset: PHAsset) -> String? {
        PHAssetResource.assetResources(for: asset).first { $0.type == .video }?.originalFilename
    }

    private nonisolated static func videos(capturedAt date: Date, excluding id: String) -> [(id: String, filename: String, date: Date)] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.predicate = NSPredicate(format: "mediaType == %d AND creationDate == %@",
                                        PHAssetMediaType.video.rawValue, date as NSDate)
        var result: [(id: String, filename: String, date: Date)] = []
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
            guard asset.localIdentifier != id, let name = originalFilename(asset), let created = asset.creationDate else { return }
            result.append((asset.localIdentifier, name, created))
        }
        return result
    }

    nonisolated static func load(_ url: URL) -> [String: CopyRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let list = try? decoder.decode([CopyRecord].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.outputAssetID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    nonisolated static func loadScan(_ url: URL) -> NameScan {
        guard let data = try? Data(contentsOf: url), let scan = try? JSONDecoder().decode(NameScan.self, from: data) else {
            return NameScan()
        }
        return scan
    }

    nonisolated static func saveScan(_ scan: NameScan, to url: URL) {
        guard let data = try? JSONEncoder().encode(scan) else { return }
        try? data.write(to: url, options: .atomic)
    }

    nonisolated static func save(_ records: [String: CopyRecord], to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sorted = records.values.sorted {
            ($0.completedAt ?? .distantPast, $0.outputAssetID) < ($1.completedAt ?? .distantPast, $1.outputAssetID)
        }
        guard let data = try? encoder.encode(sorted) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
