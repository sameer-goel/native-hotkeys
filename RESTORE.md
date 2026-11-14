# Restore on another Mac

This repository backs up the Swift source, Python build/install scripts,
Automator workflows, and project documentation. Generated executables, build
caches, test output, runtime clipboard history/screenshots, and the original
laptop's preference snapshots are excluded.

Use a Mac with macOS 26 or later and Xcode Command Line Tools (`xcode-select
--install`). Python 3 is also required. Clone the private repository:

```sh
git clone https://github.com/sameer-goel/native-hotkeys.git
cd native-hotkeys
mkdir -p bin build/module-cache runtime
swiftc -O -module-cache-path build/module-cache OCR.swift -o bin/screenshot-ocr
swiftc -O -parse-as-library -module-cache-path build/module-cache SaveScreenshot.swift -o bin/save-screenshot
swiftc -O -module-cache-path build/module-cache ShowDocs.swift -o bin/show-docs
swiftc -O -module-cache-path build/module-cache ModelAvailability.swift -o bin/model-availability
python3 ClipboardShelf/build.py
python3 install.py
open build/ClipboardShelf.app
```

The installer updates macOS Services and shortcut preferences and regenerates
the workflows with the new checkout's paths. Keep the checkout in place after
installation. Review `README.md` and `ClipboardShelf/README.md` for permissions,
usage, and test commands. Clipboard history starts empty on the new machine.
