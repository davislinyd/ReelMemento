#!/usr/bin/env bash
# Generates SYNTHETIC test videos for ReelMemento.
# These files contain no personal media: frames are ffmpeg test patterns,
# audio is a sine tone, and all metadata values are fictitious fixtures.
#
# Usage: Scripts/make_fixtures.sh [output_dir]
# Requires: ffmpeg with libx264 + libx265 (Homebrew build is fine).
set -euo pipefail

OUT="${1:-$(cd "$(dirname "$0")/.." && pwd)/ReelMementoTests/Fixtures}"
mkdir -p "$OUT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

DUR=2
FF=(ffmpeg -hide_banner -loglevel error -y)

# Common QuickTime metadata (written into the 'keys'/'mdta' atom via use_metadata_tags).
# Sets global array M (bash 3.2 compatible: no mapfile).
meta() { # $1=creationdate $2=iso6709 (may be empty) $3=model
  M=(-movflags use_metadata_tags
    -metadata "com.apple.quicktime.creationdate=$1"
    -metadata "com.apple.quicktime.make=ReelMementoTest"
    -metadata "com.apple.quicktime.model=$3"
    -metadata "com.apple.quicktime.software=ReelMemento Fixture Generator")
  if [[ -n "$2" ]]; then M+=(-metadata "com.apple.quicktime.location.ISO6709=$2"); fi
}

audio_in=(-f lavfi -t "$DUR" -i "sine=frequency=440:sample_rate=48000")
audio_enc=(-c:a aac -b:a 128k -ac 2)

# A) 4K landscape HEVC 30fps, high bitrate (noise forces bits so 1080p output is smaller).
meta "2025-08-15T14:30:00+0800" "+25.0330+121.5654+010.000/" "Fixture-4K-Landscape"
"${FF[@]}" -f lavfi -t "$DUR" -i "testsrc2=size=3840x2160:rate=30,noise=alls=25:allf=t" "${audio_in[@]}" \
  -c:v libx265 -preset ultrafast -b:v 35M -maxrate 40M -bufsize 40M -tag:v hvc1 -pix_fmt yuv420p \
  -x265-params log-level=error "${audio_enc[@]}" -metadata creation_time=2025-08-15T06:30:00Z "${M[@]}" \
  "$OUT/RM_4K_Landscape_HEVC_30fps.mov"

# B) 4K portrait H.264 60fps: stored 3840x2160 with a -90° display matrix, like iPhone portrait clips.
meta "2025-03-02T09:15:30-0700" "+40.7128-074.0060+025.500/" "Fixture-4K-Portrait"
"${FF[@]}" -f lavfi -t "$DUR" -i "testsrc2=size=3840x2160:rate=60,noise=alls=20:allf=t" "${audio_in[@]}" \
  -c:v libx264 -preset ultrafast -b:v 45M -maxrate 50M -bufsize 50M -pix_fmt yuv420p \
  "${audio_enc[@]}" "$TMP/portrait_raw.mov"
"${FF[@]}" -display_rotation:v:0 -90 -i "$TMP/portrait_raw.mov" -c copy \
  -metadata creation_time=2025-03-02T16:15:30Z "${M[@]}" "$OUT/RM_4K_Portrait_H264_60fps.mov"

# C) 1080p H.264 30fps WITHOUT GPS (tests notPresentInSource) — also tests "no upscale" for 1080p preset.
meta "2024-12-31T23:59:58+0900" "" "Fixture-1080p-NoGPS"
"${FF[@]}" -f lavfi -t "$DUR" -i "testsrc2=size=1920x1080:rate=30" "${audio_in[@]}" \
  -c:v libx264 -preset ultrafast -b:v 8M -pix_fmt yuv420p "${audio_enc[@]}" \
  -metadata creation_time=2024-12-31T14:59:58Z "${M[@]}" "$OUT/RM_1080p_NoGPS_H264_30fps.mov"

# D) 1080p HEVC 30fps with NO audio track, low bitrate (output may not be smaller — must not claim savings).
meta "2026-01-10T08:00:00+0000" "-33.8688+151.2093+005.000/" "Fixture-1080p-NoAudio"
"${FF[@]}" -f lavfi -t "$DUR" -i "testsrc2=size=1920x1080:rate=30" \
  -c:v libx265 -preset ultrafast -b:v 1M -tag:v hvc1 -pix_fmt yuv420p -x265-params log-level=error -an \
  -metadata creation_time=2026-01-10T08:00:00Z "${M[@]}" "$OUT/RM_1080p_NoAudio_HEVC_30fps.mov"

# E) 4K HDR HLG HEVC 10-bit (must be classified unsupported; never silently tone-mapped to SDR).
meta "2025-06-01T18:45:00+0200" "+48.8584+002.2945+035.000/" "Fixture-4K-HLG"
"${FF[@]}" -f lavfi -t "$DUR" -i "testsrc2=size=3840x2160:rate=30" "${audio_in[@]}" \
  -c:v libx265 -preset ultrafast -b:v 20M -tag:v hvc1 -pix_fmt yuv420p10le \
  -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc \
  -x265-params "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc" \
  "${audio_enc[@]}" -metadata creation_time=2025-06-01T16:45:00Z "${M[@]}" "$OUT/RM_4K_HDR_HLG_HEVC_30fps.mov"

# Relocate metadata to moov/meta (iPhone layout) so AVFoundation reads it as the mdta key space.
python3 "$(dirname "$0")/move_qt_meta.py" "$OUT"/RM_*.mov

echo "Fixtures written to $OUT:"
ls -lh "$OUT"/*.mov
