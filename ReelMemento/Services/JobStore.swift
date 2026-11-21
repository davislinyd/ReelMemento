import Foundation

protocol JobStoring: Sendable {
    func load() async -> [ConversionJob]
    func save(_ jobs: [ConversionJob]) async
}

/// Persists the queue as JSON in Application Support. Written atomically after every state change
/// or checkpoint (not on progress ticks) so relaunch can reconcile interrupted work.
actor JobStore: JobStoring {
    private let url: URL

    init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true))
                ?? FileManager.default.temporaryDirectory
            self.url = base.appendingPathComponent("jobs.json")
        }
    }

    func load() -> [ConversionJob] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ConversionJob].self, from: data)) ?? []
    }

    func save(_ jobs: [ConversionJob]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(jobs) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        // Reports hold exact GPS values: keep them out of device backups. Set after every write,
        // because the atomic write replaces the file and drops the flag.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var fileURL = url
        try? fileURL.setResourceValues(excluded)
    }
}
