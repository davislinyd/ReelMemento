# ReelMemento · 影憶

Compress Videos. Preserve Memories.

ReelMemento is a native SwiftUI iOS app that creates a smaller copy of a video from the Photos
library (for example 4K → 1080p HEVC) and proves, field by field, that the capture date, time zone,
GPS location, camera make/model, orientation, duration and audio survived — first in the
compressed file, then in the new Photos item.

- Compression never modifies or deletes originals. Every conversion creates a **new** Photos item.
- The Library can delete selected compressed copies, and originals that keep at least one copy.
  Originals need two confirmations, copies one; iOS confirms as well and keeps them in Recently
  Deleted for 30 days.
- Everything runs on the device. No account, analytics, ads or uploads.
- Public APIs only: PhotoKit, AVFoundation, VideoToolbox.

## Requirements

| Tool | Version used |
| --- | --- |
| Xcode | 27.2 (Swift 6, strict concurrency `complete`) |
| Deployment target | iOS 17.0 |
| XcodeGen | 2.46 (`project.yml` is the source of truth) |
| ffmpeg | only for regenerating synthetic test fixtures |

## Build

```sh
xcodegen generate
open ReelMemento.xcodeproj
```

Signing team and bundle ID are set in `project.yml` (`DEVELOPMENT_TEAM`, `PRODUCT_BUNDLE_IDENTIFIER`).

## Test

```sh
Scripts/make_fixtures.sh                     # synthetic videos → ReelMementoTests/Fixtures
xcodebuild -scheme ReelMemento -destination 'platform=iOS Simulator,name=iPhone 15 Pro' test
xcodebuild -scheme FixtureSuite -destination 'platform=iOS Simulator,name=iPhone 15 Pro' test
```

See [Documentation/TEST_PLAN.md](Documentation/TEST_PLAN.md) for the end-to-end fixture suite and
device testing with synthetic videos only.

## Localization

English and Traditional Chinese (zh-Hant). UI strings are extracted by the compiler and the
String Catalog is generated from `Scripts/translations.zh-Hant.json`:

```sh
xcodebuild -scheme ReelMemento -destination 'generic/platform=iOS Simulator' -derivedDataPath build/DD build
Scripts/gen_xcstrings.py build/DD            # fails if any key is untranslated
```

## Documentation

- [ARCHITECTURE.md](Documentation/ARCHITECTURE.md) — modules, pipeline, state machine, recovery
- [METADATA_POLICY.md](Documentation/METADATA_POLICY.md) — what is preserved, verified or excluded
- [TEST_PLAN.md](Documentation/TEST_PLAN.md) — automated and manual tests
- [KNOWN_LIMITATIONS.md](Documentation/KNOWN_LIMITATIONS.md) — what the MVP does not do
