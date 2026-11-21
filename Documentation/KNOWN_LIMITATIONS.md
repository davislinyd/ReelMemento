# Known Limitations (MVP)

- **HDR: HLG and Dolby Vision 8.4 (iPhone) are supported with HEVC output only.** The video stays
  10-bit HLG BT.2020 and the original per-frame Dolby Vision metadata is copied byte for byte
  (verified on iPhone 15 Pro, iOS 27.0.1: 657/657 frames). HDR10 (PQ), other Dolby Vision profiles,
  HDR→SDR conversion and HDR with H.264 are not supported.
- Copied Dolby Vision metadata is not rescaled. iPhone recordings use full-frame (zero) active-area
  offsets, so this is exact for them; letterboxed Dolby Vision sources would need offset rescaling.
- ProRes, slow-motion (high frame rate), Cinematic, spatial and streamed videos are skipped.
- Videos edited in Photos are skipped (only the original resource is processed; edits would be lost).
- Timed metadata tracks are counted but not copied. A real iPhone 15 Pro HDR clip carries 5 of
  them, so such videos finish as *completed with warnings* rather than *verified*.
- `mvhd` creation time becomes the export time. Photos and the app use the QuickTime
  `creationdate` item and the PHAsset creation date, both preserved.
- One job at a time, foreground only. If iOS suspends the app, the current job restarts on next
  launch; jobs that reached the Photos import step are never re-imported automatically.
- Under Limited Photos access the app can only add the copy to albums it can see.
- The unsupported-format reason is stored in the language active when the job ran.
- Synthetic fixtures carry the same QuickTime keys as iPhone recordings but are not real camera
  files; behaviour on real iPhone recordings (Dolby Vision, multiple audio channels, spatial audio,
  per-frame metadata) still needs verification with videos the owner chooses.
- Bitrate targets are heuristics (HEVC 0.10 bpp, H.264 0.16 bpp, capped at 90% of the source);
  very low-bitrate sources may not shrink. Such a copy is never saved to Photos; the job fails with
  `outputNotSmaller` and the original stays untouched.
