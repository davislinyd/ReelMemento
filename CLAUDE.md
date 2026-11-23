# ReelMemento — agent notes

- Project file is generated: edit `project.yml`, then `xcodegen generate`. Never hand-edit the pbxproj.
- Swift 6, `SWIFT_STRICT_CONCURRENCY=complete`. PhotoKit callbacks must not be MainActor-isolated
  (use `nonisolated static` helpers) or the app traps at runtime.
- Non-negotiable: compression never modifies or deletes originals; the only deletion is the user's explicit
  Library delete (copies, and an original only while one of its copies stays); never fake verification; public APIs only; no network.
- Tests only with synthetic fixtures (`Scripts/make_fixtures.sh`). Never point tests or the fixture
  suite at a personal library; on devices use Limited access with nothing selected.
- New UI strings: add the zh-Hant translation to `Scripts/translations.zh-Hant.json`, build, then run
  `Scripts/gen_xcstrings.py build/DD` (fails on missing keys).
- Unit tests: scheme `ReelMemento`. End-to-end: scheme `FixtureSuite` (see Documentation/TEST_PLAN.md).
