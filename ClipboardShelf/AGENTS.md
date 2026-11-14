# ClipboardShelf continuation guide

Read `PLAN.md`, `PROGRESS.md`, `README.md`, and `TESTING.md` before changes.
Shared workspace rules in `~/Projects/AGENTS.md` also apply.

- Swift/AppKit native app, no external packages. Keep all artifacts in the parent
  native-hotkeys project; the app bundle's position determines its runtime root.
- Source: `Core.swift` (storage/OCR), `App.swift` (UI/lifecycle/hotkey),
  `UITests.swift` (isolated native action tests), `CoreTests.swift` (storage tests).
- Direct-paste verification uses `PasteTarget.swift` compiled into the separate
  `build/ClipboardShelfPasteFixture.app`. It reads only a named UI-test clipboard.
  Never post smoke-test paste events to any other application.
- Compile with `python3 build.py`. Its absolute `build/shelf-module-cache` is
  intentional: mixing relative/absolute paths in the older module cache crashed
  the installed Swift compiler. Don't delete unrelated project caches.
- Quit the running app before replacing its executable. Do not clear its actual
  `runtime/clipboard-shelf` history for testing. All test fixtures use isolated
  `build/tests` or `build/ui-smoke/<UUID>` and private named pasteboards.
- No tests should overwrite the user's general clipboard, export synthetic
  screenshots into `~/Screenshots`, or log real copied contents.
- Keep the single-writer lock, atomic index commits, stable-generation checks,
  concealed-data handling, pin-aware eviction, and original export pixels.
- Run appropriate checks; update PROGRESS/TESTING with evidence and limitations.
