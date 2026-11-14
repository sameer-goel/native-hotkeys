# Implementation progress

## 2026-10-16 — plan and storage
- Read native-hotkeys source and existing workflow/shortcut configuration.
- Confirmed macOS 26.6 / arm64 / 8 GiB physical RAM / Swift 6.4 toolchain.
- Delegated storage + isolated core tests and independent shortcut/history
  research. Core tests report 11 groups passed, including real local Vision OCR.
- Research identified fragile 10 ms Spotlight automation and Services delivery;
  chosen direct Carbon hotkey for our own native window.
- Documented scope, memory design, history-import limitations and test gates in
  PLAN.md before UI build.
- Stage at initial checkpoint: native UI + reproducible build + clipboard study.

## 2026-10-16 — native app and verification
- Implemented AppKit window/table/preview, category/search/tag/source/date filters,
  sort modes, multi-image save, editing/pinning/deletion, local settings, menu bar
  and Carbon Option–Command–C. Store operations use one serial utility queue.
- Built optimized ad-hoc signed `build/ClipboardShelf.app`. Installer now changes
  only the clipboard Service with `--clipboard-only`; no duplicate Service key.
- Inspected clipboard formats without logging personal copied contents. Current
  data included link/text, later Chromium transient data (correctly skipped).
- Independent read-only review found queued capture, generation consistency,
  singleton, reopen, draft and permission issues; addressed in source and tests.
- Fixed initial preview representation and ambiguous inspector sizing failures.
  Subsequent UI suite: 16 passed / 0 failed, actual Carbon event delivery observed,
  synthetic-window screenshot captured. Core suite: 13 passed / 0 failed.
- Live launch independently observed hotkey delivery and foreground presentation.
- Idle empty-history footprint 39 MB, 32,272 KiB RSS, sampled CPU 0.0%. Full UI/OCR
  test peaked at ~157.8 MiB physical footprint / ~193.9 MiB RSS, including fixtures
  and screenshot capture. No claimed hard RAM cap. Details in TESTING.md.
- Wrote README handover, AGENTS continuation map and TESTING evidence. Tightened
  filter widths for long app/tag labels after inspection; final optimized rebuild
  and UI regression rerun passed all 16 groups, including hotkey and screenshot.
- Final report: `build/ui-smoke/33D7D15B-0575-4EF7-B29E-2BB167A60AAC/`.
- Relaunched production app, verified a second direct process is rejected by the
  single-writer lock, and confirmed only one ClipboardShelf process remains.
  Final Option–Command–C simulation brought the production app frontmost.
- **Status: handed over.** App running and window open. Actual history starts
  with supported copies made while running; test fixtures were kept separate.

## 2026-10-16 — readable OCR export filenames
- User requested readable text instead of the random export suffix. ClipboardShelf
  now exports `Project Plan.png`, using spaces and no timestamp or UUID. Existing
  destinations are protected by copy-without-overwrite and numbered alternatives
  (`Project Plan (2).png`, `(3)`, etc.). No-text fallback is `Screenshot.png`.
- Kept internal storage IDs for reliable history bookkeeping; these are not part
  of the exported filename. Historical exported files are not renamed.
- Updated existing naming expectations and OCR round-trip tests. Added collision
  verification against existing PNGs, unrelated files and directories; checked
  their contents survive and new exports preserve the original PNG bytes.
- Optimized rebuild and bundle validation passed. Core 13/13 and native UI 16/16
  passed, including exact readable OCR filename and Carbon hotkey delivery.
- Reopened production app with the new executable. Updated README and PLAN.

## 2026-10-16 — Favorites / pinned section
- Added a dedicated `★ Favorites (count)` category and Favorites app/menu-bar
  entries. Entering it clears old search/app/tag/date/pinned/saved filters so
  favorites across all clip types are immediately visible; subsequent filters
  can narrow them. Existing pinned records automatically belong to Favorites.
- Renamed the inspector control to `★ Favorite (keep pinned)`, with an accessible
  identifier and explanatory tooltip. Uses existing pin persistence/retention;
  no schema migration or additional background work is required.
- Native action tests check pinning image/link/text, reload persistence, navigation
  from restrictive filters, count/search, unpinning disappearance, empty state,
  and Favorites menu activation. Optimized build validated; UI **17/17 passed**,
  including hotkey delivery and the previous export/lifecycle regressions.
- Reopened the production app. Updated README, PLAN and TESTING.

## 2026-10-16 — tool-log clipboard investigation
- Added `AuditClipboard.swift`, a read-only diagnostic that checks whether current
  clipboard/history contains the reported tool-log pattern, reporting only format
  identifiers, counts and approximate source labels; never copied contents.
- Current clipboard contained the reported pattern as ordinary RTF/plain text,
  without transient/concealed markers, with a stable generation during inspection.
  Local history contained matching text records and an OCR-processed image.
- Source labels indicate frontmost app at observation, not a verified writer;
  the exact copy operation cannot be reconstructed from these observations.
  No clipboard writes, deletions or capture-policy changes were made.

## 2026-10-16 — selected-row readability
- Added an accent-aware row renderer and explicit cell foregrounds. Selected
  titles, subtitles and template icons use black on the bright green highlight;
  black/white is chosen by contrast for other system accent/inactive colors.
  Unselected rows retain standard primary/secondary label colors.
- Prevented emphasized text-field styling from forcing white over the selected
  foreground. Selection, focus and appearance changes update colors, including
  reused cells and multiple selection.
- Optimized app/bundle validation passed; existing native UI suite **17/17**
  passed. Focused the table in the synthetic screenshot fixture and visually
  verified black title/subtitle on the actual green highlight:
  `build/ui-smoke/50487C84-E96A-4F75-AFE5-7C1337B17B4D/UI-preview.png`.
- Reopened the production app with the fix.

## 2026-10-17 — easy deletion and click-to-paste
- Added list-focused Delete/Forward Delete, a prominent footer Delete selected
  button, selection counts and native right-click actions. Right-click preserves
  a selected group, otherwise selects the clicked row. Editor Delete stays local
  to the title/tag text. Explicit history deletion leaves external files alone.
- Added persisted Paste on click (default on; backward-compatible settings
  decoding). Plain row click or Paste into app/Return copies one clip, remembers
  and restores the prior external app, waits for modifier release, and invokes
  the destination's native Paste action; Command-V events are the fallback.
  No Return is sent to submit text. Clipboard/target changes abort pending paste.
- Command/Shift-click always selects without pasting. Turn Paste on click off
  for cleanup. Conflicting Copy/Delete/Paste actions are disabled while pasting.
- Delegated private native recipient fixture and seven extra integration groups.
  A focused independent review found one pending-copy bypass; added its guard.
- An initial repeat exposed a dropped key-event paste during app activation.
  Replaced the preferred delivery with the native accessible Paste menu action,
  matched by Command-V metadata rather than localized title. Subsequent two full
  UI runs each passed **24/24**, with a real row click delivering exactly one
  correct paste into the separate helper text field via native menu action.
- Core **13/13** passed after returning the exact written clipboard generation
  before metadata I/O, reducing suppression/delivery races with external copies.
- Final optimized build/bundle validation passed; production app reopened.
  Production diagnostics reports `automaticPasteAuthorized: false`: the user
  must enable ClipboardShelf in macOS Accessibility before automatic paste can
  work in the normal GUI launch. Clipboard copying remains the fallback.
- Updated README/PLAN/AGENTS/TESTING. Test helpers use private named clipboards
  and isolated history; no general clipboard was overwritten by fixtures.
