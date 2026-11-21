# Known Limitations (MVP)

- **HDR and Dolby Vision are skipped.** iPhones record HDR (Dolby Vision HLG) by default since
  iPhone 12, so many real videos will be reported as unsupported until an HDR-preserving path
  (10-bit HEVC with HLG/DV metadata) or an explicit HDR→SDR conversion with user consent is added.
- ProRes, slow-motion (high frame rate), Cinematic, spatial and streamed videos are skipped.
- Videos edited in Photos are skipped (only the original resource is processed; edits would be lost).
- Timed metadata tracks (for example per-frame location) are counted but not copied.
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
