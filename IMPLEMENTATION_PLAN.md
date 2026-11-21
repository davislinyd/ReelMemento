# ReelMemento — Implementation Plan

## Architecture
SwiftUI + MVVM. Views/ViewModels never do media work; they call services.

```
Features (SwiftUI views + @MainActor view models)
   │
ConversionQueue (@MainActor, persistence + state machine)  ──► JobStore (JSON, Application Support)
   │
ConversionPipeline (nonisolated, one job end-to-end)
   ├─ AssetResourceLoader   PhotoKit original resource → temp file (iCloud aware, cancellable)
   ├─ FormatInspector       special-format / support classification
   ├─ MetadataReader        AVFoundation + PhotoKit → MetadataSnapshot
   ├─ VideoTranscoder       AVAssetReader → VTPixelTransferSession → AVAssetWriter (.mov)
   ├─ MetadataWriter        source AVMetadataItems → writer metadata (+ write decisions)
   ├─ MetadataValidator     L1 file compare, L2 Photos compare (via MetadataNormalizer + Policy)
   └─ VideoSaveService      PHAssetCreationRequest, placeholder id, re-fetch
```

## Development sequence
1. Fixtures (`Scripts/make_fixtures.sh`, synthetic only) + XcodeGen project.
2. Phase 1: metadata engine, geometry, transcoder, PhotoKit loader/saver, unit + fixture integration tests.
3. Phase 2: SwiftUI tabs, queue, two-level verification, report UI, DEBUG fixture suite.
4. Phase 3: storage/thermal checks, persistence + crash recovery, cancellation/retry, special formats.
5. Phase 4: zh-Hant/en localization, accessibility, icon, privacy manifest, docs, Release build.
6. Real-device run on synthetic fixtures under Limited Photos access.

## Critical technical risks
| Risk | Mitigation |
|---|---|
| `AVAssetExportSession` cannot guarantee codec | Reader/Writer pipeline; codec checked via `canApply(outputSettings:)` and verified on output |
| Orientation lost when scaling | Keep pixels unrotated, scale `preferredTransform` translation, verify rotation on output |
| Metadata silently dropped by writer | Re-read output; every source item is classified (preserved / missing / excluded…) |
| PHAsset creation date / location not derived from file | Set explicitly on `PHAssetCreationRequest`, re-fetch and compare |
| Edited assets / HDR / Dolby Vision / slo-mo / cinematic / spatial | Detected and marked `unsupported` (no silent SDR conversion) |
| Duplicate import after crash | Persist "saving started" marker before `performChanges`; recovery flags candidates instead of re-importing |
| Testing against real user media | Synthetic fixtures only; device runs under Limited access with no user selection + DEBUG manifest guard |
