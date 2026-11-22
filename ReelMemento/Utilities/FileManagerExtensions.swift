import Foundation

extension FileManager {
    /// Per-job working directory in Application Support (not tmp: the system may purge tmp, and
    /// crash recovery needs the files). Protected with `.completeUntilFirstUserAuthentication` so a
    /// job running in the background can still open its files after the device locks, and excluded
    /// from backups.
    func workDirectory(for jobID: UUID) throws -> URL {
        let base = try url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Work", isDirectory: true)
            .appendingPathComponent(jobID.uuidString, isDirectory: true)
        if !fileExists(atPath: base.path) {
            try createDirectory(at: base, withIntermediateDirectories: true,
                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var dir = base
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
        }
        return base
    }

    /// Removes a job's working directory. Callers must only do this once the job can no longer
    /// need the files for recovery (terminal state, or before any Photos write).
    func removeWorkDirectory(for jobID: UUID) {
        guard let dir = try? url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("Work", isDirectory: true)
            .appendingPathComponent(jobID.uuidString, isDirectory: true) else { return }
        try? removeItem(at: dir)
    }

    func fileSize(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }
}
