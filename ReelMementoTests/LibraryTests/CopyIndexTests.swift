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

    // MARK: Deletion

    private func plan(_ selection: Set<String>, _ status: [String: CopyStatus],
                      copies: [String: Set<String>] = [:]) -> DeletionPlan {
        CopyIndex.deletionPlan(selection: selection, status: status, copiesBySource: copies)
    }

    func testEveryCopyIsDeletableAndCopiesWithoutOriginalAreCounted() {
        let p = plan(["p", "d", "u"], ["p": .copy(.present), "d": .copy(.deleted), "u": .copy(.unknown)])
        XCTAssertEqual(p.copies, ["d", "p", "u"])
        XCTAssertEqual(p.originals, [])
        XCTAssertEqual(p.lastVersionCopies, 2)
    }

    func testOriginalIsDeletableWhileACopyStays() {
        let p = plan(["src"], ["src": .hasCopy, "out": .copy(.present)], copies: ["src": ["out"]])
        XCTAssertEqual(p.originals, ["src"])
        XCTAssertEqual(p.ids, ["src"])
    }

    func testOriginalIsKeptWhenAllItsCopiesAreSelected() {
        let p = plan(["src", "out"], ["src": .hasCopy, "out": .copy(.present)], copies: ["src": ["out"]])
        XCTAssertEqual(p.copies, ["out"])
        XCTAssertEqual(p.originals, [])
        XCTAssertEqual(p.keptOriginals, 1)
    }

    func testOriginalIsDeletableWhenOneOfTwoCopiesStays() {
        let p = plan(["src", "a"], ["src": .hasCopy, "a": .copy(.present), "b": .copy(.present)],
                     copies: ["src": ["a", "b"]])
        XCTAssertEqual(p.copies, ["a"])
        XCTAssertEqual(p.originals, ["src"])
        XCTAssertEqual(p.keptOriginals, 0)
    }

    func testVideosWithoutCopiesAreIneligible() {
        let p = plan(["plain", "out"], ["out": .copy(.present)])
        XCTAssertEqual(p.ids, ["out"])
        XCTAssertEqual(p.ineligible, 1)
    }

    // MARK: Links inferred from filename and capture date

    private let captured = Date(timeIntervalSince1970: 1_755_239_400)

    func testInfersTheOnlyVideoWithSameBaseNameAndCaptureDate() {
        let candidates = [(id: "src", filename: "IMG_8976.MOV", date: captured),
                          (id: "otherName", filename: "IMG_8977.MOV", date: captured),
                          (id: "otherDate", filename: "IMG_8976.MOV", date: captured.addingTimeInterval(1)),
                          (id: "anotherCopy", filename: "IMG_8976_RM720p.MOV", date: captured)]
        let source = CopyIndex.inferSource(copyName: "IMG_8976_RM1080p.MOV", copyDate: captured, candidates: candidates)
        XCTAssertEqual(source?.id, "src")
        XCTAssertEqual(source?.filename, "IMG_8976.MOV")
    }

    func testInferenceIgnoresCaseAndExtension() {
        let candidates = [(id: "src", filename: "img_8976.mp4", date: captured)]
        XCTAssertEqual(CopyIndex.inferSource(copyName: "IMG_8976_RM.MOV", copyDate: captured, candidates: candidates)?.id, "src")
    }

    func testNoInferenceWhenAmbiguousOrMissing() {
        let twins = [(id: "a", filename: "IMG_8976.MOV", date: captured), (id: "b", filename: "IMG_8976.MOV", date: captured)]
        XCTAssertNil(CopyIndex.inferSource(copyName: "IMG_8976_RM1080p.MOV", copyDate: captured, candidates: twins))
        XCTAssertNil(CopyIndex.inferSource(copyName: "IMG_8976_RM1080p.MOV", copyDate: captured, candidates: []))
        XCTAssertNil(CopyIndex.inferSource(copyName: "IMG_8976.MOV", copyDate: captured,
                                           candidates: [(id: "a", filename: "IMG_8976.MOV", date: captured)]),
                     "only names this app gives its outputs are inferred")
    }

    func testInferredLinkCountsLikeARecord() {
        var inferred = record("out", from: "src")
        inferred.inferred = true
        XCTAssertEqual(statuses(["out", "src"], [inferred], existing: ["src"], named: ["out"]),
                       ["out": .copy(.present), "src": .hasCopy])
        XCTAssertEqual(statuses(["out"], [inferred], named: ["out"]), ["out": .copy(.deleted)])
    }

    func testReadsRecordsWrittenByVersion0_2_11AndRoundTripsInferredLinks() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("copy_records.json")
        let old = #"[{"outputAssetID":"out","sourceAssetID":"src","sourceFilename":"IMG_1.MOV","completedAt":"2026-11-22T10:31:47Z"}]"#
        try Data(old.utf8).write(to: url)
        var records = CopyIndex.load(url)
        XCTAssertNotNil(records["out"]?.completedAt)
        XCTAssertNil(records["out"]?.inferred)

        records["out2"] = CopyRecord(outputAssetID: "out2", sourceAssetID: "src2", sourceFilename: "IMG_2.MOV",
                                     completedAt: nil, inferred: true)
        CopyIndex.save(records, to: url)
        let reloaded = CopyIndex.load(url)
        XCTAssertEqual(reloaded, records)
    }

    func testNameScanRoundTripsAndMissingFileIsEmpty() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("copy_name_scan.json")
        XCTAssertEqual(CopyIndex.loadScan(url), NameScan())
        let scan = NameScan(checked: ["a", "b"], matched: ["b"])
        CopyIndex.saveScan(scan, to: url)
        XCTAssertEqual(CopyIndex.loadScan(url), scan)
    }

    func testRecordsOnlyVerifiedJobsAndPersists() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("copy_records.json")
        let index = CopyIndex(library: PhotoLibraryService(), url: url, scanURL: nil)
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

        let reloaded = CopyIndex(library: PhotoLibraryService(), url: url, scanURL: nil)
        XCTAssertEqual(reloaded.records["out"]?.sourceAssetID, "src")
        XCTAssertEqual(reloaded.records["out"]?.sourceFilename, "IMG_0001.MOV")
    }
}
