# Architecture

SwiftUI + MVVM, Swift 6 strict concurrency. Views own `@Observable` view models; services are
plain structs/actors with no UI dependencies so they can be tested without a host app.

```
App/            ReelMementoApp, AppModel (composition root), AppSettings, FixtureGuard
Features/       Library · VideoDetails · Compression · Activity · VerificationReport · Settings · Debug
Models/         CompressionProfile, ConversionState/Job, MetadataSnapshot, VerificationReport, errors
Services/       PhotoLibraryService, AssetResourceLoader, MetadataReader/Writer/Validator/Normalizer,
                MetadataPreservationPolicy, FormatInspector, VideoTranscoder, PlaybackVerifier,
                VideoSaveService, StorageMonitor, ConversionPipeline, ConversionQueue, JobStore,
                CopyIndex, ResourceUsage
Utilities/      VideoGeometry, FourCC, file helpers, locks, display formatting
```

## Conversion pipeline

`ConversionPipeline.run` executes one job and emits state changes; `ConversionQueue` owns ordering,
persistence and recovery.

| State | Work | Failure leaves |
| --- | --- | --- |
| queued | — | — |
| fetchingOriginal | `PHImageManager.requestAVAsset` (`.original`) opens the Photos library's **original** file in place — no copy (iCloud download allowed, cancellable); it is then compared byte for byte with the `.video` resource streamed by `PHAssetResourceManager.requestData` | nothing in Photos |
| readingMetadata | `MetadataReader` snapshot; `FormatInspector` rejects HDR/DV/ProRes/slo-mo/Cinematic/spatial/edited → `unsupported` | nothing |
| (storage check) | `StorageMonitor.ensureSpace` — output estimate × 2 (work file + Photos copy) + margin against free space including purgeable; the app's own work file (one output size + margin) against **really free** space, because iOS doesn't purge caches for plain file writes. The work file is deleted right after the Photos save | nothing |
| transcoding | AVAssetReader (420v) → VTPixelTransferSession scale → AVAssetWriter `.mov`; audio passthrough (AAC fallback). `StorageMonitor.WriteGuard` stops the write while 100 MB are still really free (the output can exceed its estimate); that and a full disk end as `insufficientStorage`. Before the Photos save, the real output size is checked against free space | temp file deleted |
| writingMetadata | `writer.metadata` from the `MetadataWriter` plan (every source item gets a decision) | temp file deleted |
| verifyingFile | Level 1: re-read output, `MetadataValidator.compareFiles`, decode frames (`PlaybackVerifier`); then the output must be strictly smaller than the original | **failed, nothing imported** (`fileVerificationFailed` / `outputNotSmaller`) |
| savingToPhotos | `PHAssetCreationRequest` (creationDate, CLLocation, favorite, albums); checkpoint `savingStartedAt` written **before** the request, `outputAssetID` right after | — |
| verifyingPhotosAsset | Level 2: PHAsset properties + the stored resource read in place (proven byte-identical, nothing written) and a full file comparison | completedWithWarnings |
| completedVerified / completedWithWarnings / failed / cancelled / unsupported | terminal | work dir removed |

HLG sources (including Dolby Vision 8.4) are read as 10-bit `x420`, scaled with their color
attachments, and encoded as HEVC Main10 with the source color tags. When the source has Dolby
Vision, the decoder attaches each frame's RPU (`PropagatePerFrameHDRDisplayMetadata`) and the
encoder keeps it (`PreserveDynamicHDRMetadata`); otherwise VideoToolbox regenerates it
(`HDRMetadataInsertionMode` auto). `DolbyVisionRPU` compares NAL type 62 payloads per frame.
`QualityAdvisor` warns before compression about already-compressed sources, ≥3× downscales and
regenerated Dolby Vision metadata.

Pixels are never rotated: the source `preferredTransform` is kept, with its translation scaled to the
new natural size, so orientation metadata and display size stay consistent.

## Persistence and crash recovery

`JobStore` (actor) writes `Application Support/jobs.json` atomically with
`completeUnlessOpen` file protection after every state change. On launch
`ConversionQueue.restore()`:

- non-terminal job **without** `savingStartedAt` → reset to `queued` (nothing reached Photos yet);
- job **with** `outputAssetID` → verification-only run (no second import);
- job with `savingStartedAt` but no `outputAssetID` → the import may or may not have happened:
  marked failed with `possibleDuplicateImport`; retry requires confirmation and shows candidates
  (`VideoSaveService.duplicateCandidates`).

`CopyIndex` keeps the link from each verified copy to its original in
`Application Support/copy_records.json` (written when a job completes; jobs already in `jobs.json`
are imported on launch). It is separate from the job list, so "Clear Finished" does not lose it.
On every Library reload it checks which originals still exist (`existingIdentifiers`, hidden assets
included) and marks copies "original in Photos / deleted / unknown" and originals "has a copy".
Videos named like outputs (`VideoSaveService.isOutputFilename`) without a record are linked to the
one video with the same base name and the exact same capture date (a copy keeps both), and the
link is saved as `inferred`; with no single match the original stays unknown. Filenames are read
off the main actor, once per video: checked identifiers are kept in Caches (`copy_name_scan.json`),
and a scan cut short by a newer Library reload keeps what it already checked.

Deleting from the Library (`CopyIndex.deletionPlan`, `PhotoLibraryService.deleteAssets`) accepts only
compressed copies and originals with a copy; an original qualifies only while at least one of its
copies is not selected, so a delete never removes every version. Other selected videos are kept.
The app confirms once, again for originals, and `PHAssetChangeRequest.deleteAssets` then shows the
iOS confirmation; deleted items stay in Recently Deleted. The plan is re-checked before deleting.

The Library reloads only for Photos changes that touch its own video fetch (`changeDetails(for:)`;
photos, iCloud sync and analysis of other assets are ignored), at most once every 2 s, and refreshes
the size and filename scans only when the video list or access mode actually changed.

On iOS 26+ each queue run submits a `BGContinuedProcessingTask` (identifier
`com.reelmemento.app.conversion.<UUID>`, strategy `.fail`), so the iCloud download and the transcode
continue after the user switches apps; the system shows the reported progress and lets the user stop
it. Below iOS 26, or when the system declines the request, a `beginBackgroundTask` grace period is
all there is. When background time ends (either way), the active cancellable job is put back in the
queue and every waiting job is held until the user taps Resume. Work files use
`.completeUntilFirstUserAuthentication` so background work keeps going while the device is locked.
Thermal state `serious`/`critical` pauses the queue (`ThermalGate`): between jobs, and between
frames inside a transcode (the video pump blocks, so a long video pauses too). Work resumes only
at `nominal`, so it doesn't restart as soon as the device dips below `serious` and heat up again.

## Concurrency notes

- `ConversionQueue`, view models and `FixtureHarness` are `@MainActor`.
- PhotoKit invokes change blocks and result handlers on its own queues; those closures live in
  `nonisolated static` functions so Swift 6 does not trap on MainActor isolation checks.
- AVAssetWriter input pumping runs on dedicated `.userInitiated` serial queues.

## Fixture mode (DEBUG only)

`-RMFixtureMode YES` enables `FixtureGuard`: the Library and the pipeline only accept asset IDs from
`Documents/fixture_manifest.json`, which lists synthetic videos imported by `FixtureHarness`.
`-RMRunFixtureSuite YES` also imports fixtures, runs all jobs and writes
`Documents/fixture_suite_report.json`. None of this code is compiled into Release builds.
