# ClipboardShelf

A native Swift/AppKit clipboard history for images, text, links and file references.
Capture and storage are local; image naming uses Apple's on-device Vision OCR only
when you save an image. No network service, AI model, package dependency or
background OCR is used. **Open link** deliberately opens a selected URL in your
browser.

## Open and capture

```sh
open ~/Projects/native-hotkeys/build/ClipboardShelf.app
```

- **Option–Command–C (⌥⌘C)** shows the window while the app is running. The
  clipboard icon in the menu bar and the Dock icon also reopen it.
- Closing the window keeps capture running. **Quit ClipboardShelf** (⌘Q) stops
  capture and releases the shortcut. No login item or automatic startup is installed.
- **Pause / Resume** controls collection; the pause setting survives relaunch.
  Collection also stops while the screen/session is locked or inactive. Resume
  and unlock skip changes from that interval rather than importing them.
- **Capture current** retries the current clipboard while collection is active;
  source exclusions and concealed-data checks still apply.
- **Paste on click** is enabled by default. Focus the destination text field,
  open ClipboardShelf with ⌥⌘C, and click a clip: the app copies it, returns to
  the previous application and invokes its native Paste command (⌘V fallback).
  **Paste into app**
  and Return with one list item selected do the same. The destination editor
  must accept the selected content type (for example, images in an image-capable
  editor). No Return/Enter is sent to submit text.
- Automatic paste requires **System Settings → Privacy & Security → Accessibility
  → ClipboardShelf**. On first use without permission macOS can prompt; the clip
  is still copied so you can paste manually. No Accessibility is needed merely
  to browse history or use the global shortcut. After granting access, focus
  your destination app and reopen ClipboardShelf before selecting a clip.
- If macOS denies clipboard access, check **System Settings → Privacy & Security
  → Paste from Other Apps → ClipboardShelf → Allow**.

The app checks clipboard changes about once per second, with timer tolerance.
Copies replaced faster than that can be missed. The current clipboard may be
captured at startup, but there is no retrospective import: the public pasteboard
contains current content, not a chronological history. There is no supported
public bulk import of Spotlight's history here, and no private-database scraping.
To bring an old Spotlight item across, recopy it manually while ClipboardShelf is
running and collecting. Copies missed while quit, paused, locked or excluded
cannot otherwise be reconstructed.

## Find and use items

| Control | Behavior |
| --- | --- |
| All / Images / Text / Links / Files | Filter by captured type. |
| ★ Favorites (count) | Jump straight to all pinned favorites, across content types. Clears previous search/app/tag/date/saved filters on entry; search and filters can then narrow favorites. Also available in the clipboard menu-bar menu. |
| App, tag, date | Combine source/tag filters with Any time, Last 24 hours, Last 7 days or Last 30 days. Dates use last-copy time. |
| Sort | Newest first, Oldest first, Title A–Z or Source app. |
| Search | Match every whitespace-separated term across title, text, source name and tags; case- and accent-insensitive. Exported image OCR becomes searchable after saving. |
| Pinned / Saved | Show pinned records or records with a saved-image path. Saved is a recorded export, not a guarantee the external file still exists. |

Turn **Paste on click** off to select/preview clips for cleanup without pasting.
Command-click toggles individual selections and Shift-click selects a range;
these modifier-clicks never paste, even when Paste on click is enabled.
With the list focused, **⌘A** selects all rows in the current filtered view.
**Save image · OCR name** exports every selected image, ignoring non-image rows;
**Delete selected**, the **Delete/Forward Delete** keys with list focus, or
**right-click → Delete selected** remove the selected history entries immediately.
Right-click preserves a selected group, or selects the clicked row if outside it.
Delete inside a title/tag editor edits text rather than removing history.
Deleting history does not erase a copy already on the system clipboard, another
clipboard manager's history, exported images, or referenced files.
Copy, title/tag edits, pin, link
opening and saved-file reveal act on the single row shown in the detail pane.

- **Copy again** only copies, without changing the destination app. In selection-
  only mode, double-click also copies. Copying or pasting updates recency.
  Duplicate captured content refreshes
  its existing record instead of creating another row.
- Edit the title and comma-separated tags, then click **Apply title & tags**.
  Selecting a different item discards unapplied drafts. Check **★ Favorite (keep
  pinned)** to add a clip to Favorites; uncheck to remove it. This also immediately
  applies the current title and tags. Existing pinned clips are already favorites.
- **Clear unpinned…** preserves pinned history. Explicit **Delete** can remove
  pinned items too. Deleting history never removes already exported screenshots
  or the original files referenced by file records.

### Save images to Screenshots

Select images and click **Save image · OCR name**. PNGs go to `~/Screenshots`;
**Show saved file** reveals the selected record's latest export in Finder.

The first useful OCR line supplies a sanitized short filename with spaces, such
as `Project Plan.png`. There is no timestamp or random suffix. If a name already
exists, the next free numbered name is used: `Project Plan (2).png`, `(3)`, etc.
With no readable text, or if recognition fails, the name starts at `Screenshot.png`.
OCR text and the new
title are stored in history after export, replacing the image's prior title.
Repeated saves create distinct numbered files. Original PNG bytes are preserved; TIFF
clipboard images are converted to PNG during capture. OCR uses a downsampled
image, not the export's full-resolution pixels. Filenames can expose recognized
text to anyone who sees the exported file.

## Formats, privacy and limits

- Images take precedence over alternate text/link representations. PNG and TIFF
  clipboard images are supported. Text is capped at **1 MiB** and image input
  (including converted PNG output) at **30 MiB**; images over 40 megapixels or
  40,000 pixels per side are rejected.
- **Files are references, not backups.** Their file URLs are stored and can be
  copied again; moving or deleting the original may break the reference.
- A link must be one standalone `http://` or `https://` URL with a host and no
  whitespace. Prose containing URLs and other schemes remain text. RTF/HTML are
  captured only through an available plain-text fallback; formatting is not
  preserved, and unsupported binary-only clipboard data is skipped.
- Concealed, transient, autogenerated and password-marked clipboard content is
  skipped. Default source exclusions are Keychain Access
  (`com.apple.keychainaccess`), 1Password (`com.1password.1password`,
  `com.agilebits.onepassword7`) and Bitwarden (`com.bitwarden.desktop`). Change
  the comma-separated exact bundle IDs in **Settings**.
- Source attribution is approximate: it uses the frontmost app when the change
  is observed, not a verified clipboard author. Exclusions depend on that same
  approximation; unmarked sensitive text from another app can still be stored.
- Defaults are **200 entries / 128 MiB** of local storage. Settings allow
  20–1000 entries and 32–2048 MiB. The oldest unpinned items, by last-copy time,
  are evicted first. Pinned records count toward usage but cannot be evicted, so
  they can push usage beyond either limit and displace unpinned history. Saving
  an image does not pin it. These are disk/history limits, not RAM limits.

### Local data

The app derives its data location from the bundle's position in this project:

```text
~/Projects/native-hotkeys/runtime/clipboard-shelf/
├── index.json       # text, OCR, titles, tags, sources, dates, pins, saved paths
├── images/          # captured PNG originals (TIFF converted at capture)
├── thumbnails/      # bounded image thumbnails
├── settings.json    # created on settings/pause changes
└── instance.lock    # prevents concurrent writers
```

Diagnostics mode can also write `diagnostics.json` here. Directories use private
`0700` permissions and history/settings/image files use `0600`. **This is not
application encryption**; clipboard text is readable in the JSON by your account.
Exported PNGs live separately in `~/Screenshots`. Quit the app before making a
consistent backup of the data root. Startup errors do not automatically reset an
unreadable existing history.

## Build, install and verification

Requires macOS 15.4 or later, Python 3 and the Xcode command-line Swift toolchain.
Run these commands from `~/Projects/native-hotkeys/ClipboardShelf`:

```sh
python3 build.py                 # optimized app build, ad-hoc signing and validation
python3 build.py --test          # rebuild and run isolated core tests
python3 build.py --install       # rebuild and update Native Clipboard History Service
```

`--test` and `--install` may be combined. The generated bundle is a locally
ad-hoc-signed app, not a notarized distribution. Quit a running copy before
rebuilding/relaunching it to use the new executable.

`--install` makes the original **Native Clipboard History** Service a launcher
for this app and clears its Services shortcut, so the app's global ⌥⌘C binding
has no duplicate Service binding. The Service remains available from Services
menus when the app is not running. Workflows in `../workflows/` are linked into
`~/Library/Services`; **do not move this project while those links are active**.
The app's data path also depends on the bundle staying in `../build/`.

If ⌥⌘C is unavailable, use the menu bar or Dock, remove a conflicting shortcut
and relaunch. A Services shortcut can be changed manually under **System Settings
→ Keyboard → Keyboard Shortcuts → Services → Native Clipboard History**; assigning
the same combination while ClipboardShelf runs creates a conflict. For occasional
access to the previous Spotlight launcher, the old script remains callable:

```sh
/usr/bin/osascript ../clipboard.applescript
```

That script requires Accessibility/System Events permissions and relies on
Spotlight keyboard timing; it is not a verified automatic rollback. Changing the
Service shortcut alone does not restore the old launcher behavior.

### Optional UI smoke test

After building, run the executable **inside its app bundle**, from the same
ClipboardShelf directory, in an interactive macOS session:

```sh
../build/ClipboardShelf.app/Contents/MacOS/ClipboardShelf --ui-smoke-test
```

This opens a test window using synthetic fixtures, a private named pasteboard and
an isolated `../build/ui-smoke/<UUID>/` store, including test exports. It does not
use normal history or the general clipboard. Results are written to
`smoke-results.json` in that store; optional window capture is `UI-preview.png`.
Direct paste is checked with a separate native test recipient built as
`../build/ClipboardShelfPasteFixture.app`. It is launched only by UI tests, reads
only the named synthetic pasteboard, and reports received character counts and
an expected-content boolean. It never reads or replaces the general clipboard.
Hotkey delivery, direct paste and window capture have separate permission/environment results;
a passing main test summary alone does not establish either. A running normal
instance may already own the shortcut.

Verification evidence and measured RAM/CPU are in [TESTING.md](TESTING.md).
An initial empty-history idle run measured about 39 MB physical footprint;
OCR/image processing temporarily uses more. This is not a guaranteed RAM limit.
See [PLAN.md](PLAN.md) for scope and [PROGRESS.md](PROGRESS.md) for the implementation
ledger. The [parent README](../README.md) also documents the screenshot workflows.
