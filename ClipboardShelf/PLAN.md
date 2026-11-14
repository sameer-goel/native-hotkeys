# ClipboardShelf — requirements and implementation ledger

## Goal
Give this 8 GB Mac a local, native clipboard history with distinct image, text,
link and file views; useful sorting, search and manual tags; and one-click image
export to `~/Screenshots` using on-device OCR filenames.

## Agreed scope
- Swift/AppKit, no Electron, browser runtime, package dependencies, network APIs,
  Foundation Models, embedding model or continuously running OCR.
- Option–Command–C presents our own window. Menu-bar and Dock access also work.
- Observe pasteboard change count on a coalescible 1-second timer while running;
  only read/capture when it changes. Closing the window keeps collection active;
  Quit stops collection. Pause is explicit and persistent.
- Start with 200 entries / 128 MiB disk budget. Pinned entries are exempt from
  eviction. Settings control limits and excluded source bundle IDs.
- Originals on disk; bounded thumbnails in a small cache; one bounded preview.
- All / Images / Text / Links / Files; search; tag/source/date filters; recent,
  oldest, alphabetical and source sorting; pinned/saved filters.
- Dedicated ★ Favorites section with total count and menu-bar shortcut entry;
  favorites reuse the persistent pinned state and survive automatic trimming.
  Entering Favorites clears restrictive filters to reveal all favorites at once.
- Copy again, edit title/tags, pin, delete, clear unpinned, reveal exported file.
- Click-to-paste (default on) copies a single selected clip, restores the previous
  active app/text field, and invokes its native Paste menu item (Command-V event
  fallback) after an Accessibility check. Explicit Paste button/Return also available. Clipboard or
  target changes cancel pending delivery; no Enter is sent to submit text.
- Selection-only cleanup mode, Command/Shift multi-selection, list-focused
  Delete/Forward Delete, footer Delete selected and native right-click menu.
- Save selected images as PNG to `~/Screenshots`: OCR first useful line, safe
  short filename with spaces and no timestamp/random suffix; on collision use
  ` (2)`, ` (3)`, etc. No readable text -> `Screenshot.png`.
- Store OCR text only after export, so later search can find it. No background
  OCR or promises of semantic/AI naming. Future brain-map analysis is outside v1.

## History availability
NSPasteboard contains current contents, not a chronological history. No supported
public bulk API for Apple's Spotlight history was found. Never scrape private
databases. User can recopy old items in Spotlight for collection here. Content
copied while this app is quit, paused, locked or excluded cannot be recovered.
Format inspection logs metadata/counts only, not personal copied text.

## Architecture / ownership
- `Core.swift` — delegated storage engine; JSON metadata, atomic writes, SHA256
  deduplication, image classification, ImageIO thumbnails and Vision export OCR.
- `CoreTests.swift` — delegated isolated tests; private named pasteboards and
  synthetic fixtures, never replacing the general pasteboard.
- `App.swift` — native UI, serial store queue, change-count timer, preferences,
  Carbon global hotkey, lock handling, bounded thumbnails/preview.
- `build.py` — reproducible optimized compile and app bundle; update original
  Services launcher to open this app, with Carbon owning the keyboard shortcut.
- `InspectClipboard.swift` — current pasteboard format/count inspection only.
- `PasteTarget.swift` — isolated native recipient for direct-paste verification;
  reads only a private named synthetic pasteboard, never the general clipboard.
- `README.md`, `TESTING.md`, `PROGRESS.md` — handover, verification evidence and
  resumable implementation history, updated as work completes.

All source, application bundle, generated fixtures and local history stay within
`~/Projects/native-hotkeys`. App data: `runtime/clipboard-shelf/`. Exported files
go to the user's requested existing `~/Screenshots` destination.

## Verification gates
1. Core tests: types, file round-trip, lossless PNG, dedup, tags/search, reload,
   retention, concealed data, malformed index, OCR naming and exports.
2. Optimized app build and bundle validation, no signing/notarization service.
3. Native UI smoke test with an isolated store and private pasteboard; filter,
   selection, image preview, edits, copy/export, persistence, hotkey and reopen.
4. Live launch + Option–Command–C event verification; inspect actual formats,
   ensure no clipboard clobbering; measure settled RAM/CPU with ps/footprint.
5. Independent code review, fixes, focused regression tests and handover.

## Known boundaries
- One-second sampling may miss copies replaced faster than the interval.
- Source app attribution is best effort (frontmost app at observation time).
- RTF/HTML use plain-text fallback; unsupported binary-only data is skipped.
- Default text cap 1 MiB, image cap 30 MiB. Limits and pinned items mean this
  is a bounded history, not an archival backup.
- History is local files with private permissions, not application encryption.
- No login item installed automatically; capture requires the app to be running.
