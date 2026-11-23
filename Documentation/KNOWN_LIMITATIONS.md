# Known Limitations (MVP)

- **HDR: HLG and Dolby Vision 8.4 (iPhone) are supported with HEVC output only.** The video stays
  10-bit HLG BT.2020 and the original per-frame Dolby Vision metadata is copied byte for byte
  (verified on iPhone 15 Pro, iOS 27.0.1: 657/657 frames). HDR10 (PQ), other Dolby Vision profiles,
  HDR→SDR conversion and HDR with H.264 are not supported.
- Copied Dolby Vision metadata is not rescaled. iPhone recordings use full-frame (zero) active-area
  offsets, so this is exact for them; letterboxed Dolby Vision sources would need offset rescaling.
- ProRes, slow-motion (high frame rate), Cinematic, spatial and streamed videos are skipped.
- Videos edited in Photos are skipped (only the original resource is processed; edits would be lost).
- Timed metadata tracks are copied sample for sample (payload, timing as presented, link to the
  video track). Verified on an iPhone 15 Pro clip: video-orientation, detected-face,
  live-photo-info, scene-illuminance and segment-identifier, 5/5 identical. Values are not
  rewritten: a track that stores pixel coordinates would still refer to the original resolution
  (the test clip's face track contained no faces, so this was not exercised).
- Live Photo still-frame markers (`still-image-time`) are never copied.
- `mvhd` creation time becomes the export time. Photos and the app use the QuickTime
  `creationdate` item and the PHAsset creation date, both preserved.
- One job at a time. Background processing needs iOS 26+ and is not guaranteed: iOS may stop it
  (load, battery, or the user) and below iOS 26 only a short grace period exists. When it stops, the
  current job restarts from the beginning and the rest wait for Resume; jobs that reached the Photos
  import step are never re-imported automatically.
- Under Limited Photos access the app can only add the copy to albums it can see.
- The unsupported-format reason is stored in the language active when the job ran.
- Synthetic fixtures carry the same QuickTime keys as iPhone recordings but are not real camera
  files; behaviour on real iPhone recordings (Dolby Vision, multiple audio channels, spatial audio,
  per-frame metadata) still needs verification with videos the owner chooses.
- Bitrate targets are heuristics (HEVC 0.10 bpp, H.264 0.16 bpp, capped at 90% of the source);
  very low-bitrate sources may not shrink. Such a copy is never saved to Photos; the job fails with
  `outputNotSmaller` and the original stays untouched.
- **File sizes in the Library.** PhotoKit has no public file-size property, so sizes are read from
  the original file when it is on the device (nothing is downloaded) and cached in
  `Caches/video_sizes.json`. For originals stored only in iCloud the size is an estimate from
  duration and resolution (iPhone HEVC 30 fps rates: 4K 170, 1080p 60, 720p 40, SD 20 MB/min) and
  is always marked "≈"; 60 fps and H.264 recordings are underestimated. Estimates take part in the
  size filter. A cached size is reused until Photos reports a newer modification date. An
  estimate is replaced by the real size when the details screen reads the original on the device
  or a conversion of the video completes.
- Long-press previews never download. An iCloud-only original can be streamed only after the user
  chooses "Stream from iCloud", which shows a persistent network-use notice (PhotoKit streams it;
  the app makes no network requests itself).
- **Playback.** "Play" (Library long-press menu, details screen) plays the unedited original
  straight from the Photos library's own file: no copy, no network. AirPlay and Picture in Picture
  are the ways to watch elsewhere. There is no "Open in another app": iOS can only hand a Photos
  file to another app by copying it into that app's container, which would duplicate the video.
- **Show in Library.** iOS has no public API to open a specific item in Photos, so "Show in
  Library" scrolls to the compressed copy in ReelMemento's own Library (resetting filters that hide
  it) and the Activity row shows its capture date, which equals the original's. In fixture mode the
  Library lists only the source fixtures, so the copy is reported as not found.
- **Original deleted or not.** A copy's original counts as deleted when PhotoKit no longer returns
  it (this includes videos in Recently Deleted; hidden videos count as present). With Limited
  access a missing original may just be unselected, so it is shown as "can't check" instead.
  Links use local identifiers, which are only stable on the same device; after restoring to another
  device the links may not match. Copies without a record (made before version 0.2.11 and cleared
  from Activity) are linked by their `…_RM<resolution>.MOV` name and capture date to the one video
  with the same base name and date. If the original's date was changed in Photos, or two videos
  share name and date, the original stays unknown; if it was already deleted before the link was
  made, it can only show as unknown, not deleted.
  In fixture mode the Library lists only the source fixtures, so no copy badges appear.
- **Deleting.** iOS always shows its own confirmation after the app's (public API, no way around it).
  Videos marked as copies only by their name can be deleted like any copy, and a copy whose original
  is deleted or can't be checked may be the last version; the confirmation says so.
- **Resource usage** during compression covers this app only: CPU as a share of all cores and the
  memory footprint as a share of the device's RAM. GPU usage is not shown: iOS has no public API for
  it, and encoding runs on the hardware media engine rather than the GPU.
