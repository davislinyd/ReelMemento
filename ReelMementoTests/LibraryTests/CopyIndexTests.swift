import XCTest
@testable import ReelMemento

/// Synthetic identifiers only; no Photos library access.
@MainActor
final class CopyIndexTests: XCTestCase {
    private func record(_ output: String, from source: String) -> CopyRecord {
        CopyRecord(outputAssetID: output, sourceAssetID: source, sourceFilename: "\(source).MOV", completedAt: Date())
    }

    private func statuses(_ assetIDs: Set<String>, _ records: [CopyRecord], existing: Set<String> = [],
                          named: Set<String> = [], limited: Bool = false) -> [String: CopyStatus] {
        CopyIndex.statuses(assetIDs: assetIDs, records: Dictionary(uniqueKeysWithValues: records.map { ($0.outputAssetID, $0) }),
                           existingSources: existing, nameMatched: named, limited: limited)
    }

    func testCopyWithOriginalPresentMarksBoth() {
        let s = statuses(["out", "src", "other"], [record("out", from: "src")], existing: ["src"])
        XCTAssertEqual(s, ["out": .copy(.present), "src": .hasCopy])
    }

    func testMissingOriginalIsDeletedWithFullAccess() {
        XCTAssertEqual(statuses(["out"], [record("out", from: "src")]), ["out": .copy(.deleted)])
    }

    func testMissingOriginalIsUnknownWithLimitedAccess() {
        XCTAssertEqual(statuses(["out"], [record("out", from: "src")], limited: true), ["out": .copy(.unknown)])
    }

    func testHiddenOriginalOutsideTheLibraryStillCountsAsPresent() {
        XCTAssertEqual(statuses(["out"], [record("out", from: "src")], existing: ["src"]), ["out": .copy(.present)])
    }

    func testNameMatchWithoutRecordIsUnknownAndRecordWins() {
        let s = statuses(["named", "out"], [record("out", from: "src")], existing: ["src"], named: ["named", "out"])
        XCTAssertEqual(s, ["named": .copy(.unknown), "out": .copy(.present)])
    }

    func testOriginalIsNotMarkedWhenItsCopyIsGone() {
        XCTAssertEqual(statuses(["src"], [record("out", from: "src")], existing: ["src"]), [:])
    }

    func testBeingACopyWinsOverHavingOne() {
        let s = statuses(["a", "b", "c"], [record("b", from: "a"), record("c", from: "b")], existing: ["a", "b"])
        XCTAssertEqual(s, ["a": .hasCopy, "b": .copy(.present), "c": .copy(.present)])
    }

    func testRecordsOnlyVerifiedJobsAndPersists() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("copy_records.json")
        let index = CopyIndex(library: PhotoLibraryService(), url: url)
        var job = ConversionJob(sourceAssetID: "src", sourceFilename: "IMG_0001.MOV", profile: .default)
        job.outputAssetID = "out"
        job.state = .failed
        index.record(job)
        XCTAssertTrue(index.records.isEmpty, "failed jobs are not recorded")

        job.state = .completedWithWarnings
        index.record(job)
        index.record(job)
        XCTAssertEqual(index.records.count, 1)

        var noOutput = ConversionJob(sourceAssetID: "x", sourceFilename: nil, profile: .default)
        noOutput.state = .completedVerified
        index.record(noOutput)
        XCTAssertEqual(index.records.count, 1)

        let reloaded = CopyIndex(library: PhotoLibraryService(), url: url)
        XCTAssertEqual(reloaded.records["out"]?.sourceAssetID, "src")
        XCTAssertEqual(reloaded.records["out"]?.sourceFilename, "IMG_0001.MOV")
    }
}
