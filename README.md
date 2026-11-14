# Native hotkeys

- Control-Option-S: macOS selected-area screenshot to clipboard (symbolic hotkey 31).
- Option-Command-S: selected-area screenshot saved to `/Users/440k/Screenshots`, then named from its text. Example: `October-Project-Plan-2026-10-15_14-30-05-123-ab12.png`.
- Option-Command-C: opens **ClipboardShelf**, our native local clipboard organizer, while the app is running. Open `build/ClipboardShelf.app` first. [Usage, build and data details](ClipboardShelf/README.md).
- Control-Option-O: select an area, recognize its text with Apple's Vision framework, copy the text.

The screenshot/OCR workflows run only when invoked. **ClipboardShelf** is a resident native app while open: it checks clipboard changes once per second, stores history locally, and stops collecting when quit. No login item, launch agent or package dependency is installed. OCR needs no cloud API. Temporary screenshot-OCR captures are restricted to this project's runtime folder and removed after processing. See [ClipboardShelf verification and RAM measurements](ClipboardShelf/TESTING.md).

Naming uses Apple's Vision OCR. If Apple's on-device Foundation Models language model is available, it creates a short title from the OCR text; otherwise the first meaningful text line supplies the name. Pictures without readable text use the active app name or Screenshot. Names include a timestamp and random suffix. The original capture is saved before naming; a naming failure preserves it. Existing screenshots are not renamed. Screenshots are not sent to a server. The filename can reveal text from the screenshot.

On this Mac the Foundation Models availability check reported `appleIntelligenceNotEnabled`. Apple Intelligence was not enabled or downloaded by this setup. On macOS 26 the public model prompt accepts text, so this implementation uses OCR rather than image input. Enabling Apple Intelligence later lets the same workflow use its on-device model, which can add latency and memory use; no RAM savings are promised. Only the Option-Command-S workflow does automatic naming.

The workflows in `workflows/` are linked into `~/Library/Services/`. Do not move this project while using them. Hotkeys are registered in the macOS symbolic-hotkey and Services preferences. Preferences from before installation are saved in `backups/`.

## First use

macOS can require Screen & System Audio Recording permission for the screenshot OCR workflow. ClipboardShelf's window/hotkey does not automate Spotlight or require Accessibility, but its optional click-to-paste feature needs Accessibility permission for ClipboardShelf. Allow clipboard access under Privacy & Security → Paste from Other Apps if macOS requests it. The retained legacy `clipboard.applescript` still requires Accessibility and System Events permission if invoked directly.

Services shortcuts may require reopening the app you are using, or logging out and back in. Check Keyboard → Keyboard Shortcuts → Services for Native Clipboard History and Native Screenshot OCR. Screenshot configuration is under Screenshots.

## Verification

`bin/screenshot-ocr --self-test` generates a synthetic image and checks recognition without changing the clipboard. Passed on this Mac. macOS Services registration and preference values were verified. ClipboardShelf passed isolated core and UI tests, including actual global hotkey delivery; see [TESTING.md](ClipboardShelf/TESTING.md). Interactive screenshot selection was not triggered during setup.

## Rebuild

Run commands from this folder:

```sh
mkdir -p build/module-cache
swiftc -O -module-cache-path build/module-cache OCR.swift -o bin/screenshot-ocr
swiftc -O -parse-as-library -module-cache-path build/module-cache SaveScreenshot.swift -o bin/save-screenshot
python3 install.py
```

For ClipboardShelf, run `python3 build.py --test --install` from `ClipboardShelf/`.
