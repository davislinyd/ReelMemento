# Metadata Policy

ReelMemento never reports a value as preserved unless it re-read it from the new file or the new
Photos item. Each row in a report has one status:

| Status | Meaning |
| --- | --- |
| preserved | equal within tolerance |
| changedAsExpected | intentionally different (resolution, codec, bitrate, file size, asset ID) |
| notPresentInSource | the original did not have it — nothing to preserve |
| missing | present in the original, absent in the output |
| mismatched | present in both, different beyond tolerance |
| unsupported | cannot be carried by the output format |
| unverifiable | could not be read back |

A job is **completedVerified** only if every required row is acceptable at all levels;
otherwise **completedWithWarnings** (after import) or **failed** (before import).

## Verification levels

1. **file** — original file → compressed file, before anything is imported.
2. **photosAsset** — original PHAsset → new PHAsset (creation date, location, favorite, albums, type).
3. **importedFile** — original file → the resource Photos actually stored (read in place and re-read).

## Fields

| Field | Required (strict) | Always required | Tolerance |
| --- | --- | --- | --- |
| Capture date (`com.apple.quicktime.creationdate`) | ✓ | | 1 ms, offset must match |
| Time zone offset | reported | | exact |
| GPS location (ISO 6709) | ✓ | | 1e-5°; altitude 0.01 m |
| Camera make / model | ✓ | | exact |
| Software, other QuickTime items | reported | | exact |
| Duration | ✓ | | 1 frame |
| Orientation (rotation, mirroring) | | ✓ | exact |
| Display size / resolution | | ✓ | expected target |
| Video codec | | ✓ | expected target |
| Audio tracks (count, format, channels) | | ✓ | exact |
| Dynamic range (transfer, primaries, matrix, bit depth) | | ✓ | exact; HDR never becomes SDR |
| Dolby Vision per-frame metadata (RPU) | reported | | byte-identical on every frame to count as preserved; regenerated = expected change |
| Timed metadata tracks (identifiers, samples, presented timing) | reported | | identical SHA-256 per track |
| Brightness of sampled frames (10/50/90 %) | reported | | mean Δ ≤ 0.02, 99th-percentile Δ ≤ 0.03 (normalized 10-bit luma) |
| Playback (frames decode at expected size) | | ✓ | — |
| Photos creation date / location / media type | ✓ | | as above |
| Favorite / albums | when enabled | | exact |

Relaxed mode (Strict off) turns optional-field failures into warnings; always-required fields are
never relaxed.

## Capture date rules

- `com.apple.quicktime.creationdate` keeps its original string including the UTC offset.
- A date without an offset is never assigned a guessed time zone.
- The movie header (`mvhd`) creation time becomes the export time; it is not used as the capture
  date by iOS Photos and is reported, not required.

## Intentionally excluded

| Item | Reason |
| --- | --- |
| `com.apple.quicktime.content.identifier`, `live-photo.*` | would pair the copy with the original's Live Photo |
| encoder / tool tags (`encoder`, `©too`) | describe the original encoder, not the new file |
| timed metadata track marking a Live Photo still frame (`still-image-time`) | would turn the copy into half of a Live Photo |

Every source metadata item receives exactly one decision (written / intentionally excluded /
unsupported), shown under **Not Copied** in the report.

## Privacy

Exported JSON reports remove GPS coordinates and raw location strings. The app never logs
coordinates.
