#!/usr/bin/env python3
"""Build a dependency-free local native app and optionally update its Service."""
import argparse
import pathlib
import plistlib
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
APP = BUILD / "ClipboardShelf.app"

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--install", action="store_true", help="Point the existing clipboard Service at this app")
parser.add_argument("--test", action="store_true", help="Build and run isolated core tests")
args = parser.parse_args()

BUILD.mkdir(exist_ok=True)
(BUILD / "shelf-module-cache").mkdir(exist_ok=True)
macos = APP / "Contents/MacOS"
resources = APP / "Contents/Resources"
macos.mkdir(parents=True, exist_ok=True)
resources.mkdir(exist_ok=True)
info = {
    "CFBundleIdentifier": "local.440k.ClipboardShelf",
    "CFBundleName": "ClipboardShelf",
    "CFBundleDisplayName": "ClipboardShelf",
    "CFBundleExecutable": "ClipboardShelf",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "1.0",
    "CFBundleVersion": "1",
    "LSMinimumSystemVersion": "15.4",
    "NSHighResolutionCapable": True,
    "NSPrincipalClass": "NSApplication",
    "NSPasteboardUsageDescription": "Keep a local, searchable clipboard history of the images, text and links you copy while ClipboardShelf is running.",
}
(APP / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
compiler = ["xcrun", "swiftc", "-O", "-module-cache-path", str(BUILD / "shelf-module-cache")]
subprocess.run(compiler + ["Core.swift", "App.swift", "UITests.swift", "-o", str(macos / "ClipboardShelf")], cwd=HERE, check=True)
subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(APP)], check=True)
subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(APP)], check=True)
subprocess.run(["/usr/bin/plutil", "-lint", str(APP / "Contents/Info.plist")], check=True)
# Separate native recipient for end-to-end paste checks. It reads only an
# explicitly named synthetic test clipboard and never runs during normal use.
fixture = BUILD / "ClipboardShelfPasteFixture.app"
fixture_macos = fixture / "Contents/MacOS"
fixture_macos.mkdir(parents=True, exist_ok=True)
fixture_info = dict(info)
fixture_info.update({"CFBundleIdentifier": "local.440k.ClipboardShelf.PasteFixture",
                     "CFBundleName": "ClipboardShelfPasteFixture",
                     "CFBundleDisplayName": "ClipboardShelf Paste Fixture",
                     "CFBundleExecutable": "ClipboardShelfPasteFixture"})
(fixture / "Contents/Info.plist").write_bytes(plistlib.dumps(fixture_info))
subprocess.run(compiler + ["-parse-as-library", "PasteTarget.swift", "-o", str(fixture_macos / "ClipboardShelfPasteFixture")], cwd=HERE, check=True)
subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(fixture)], check=True)
if args.test:
    test = BUILD / "clipboard-core-tests"
    subprocess.run(compiler + ["Core.swift", "CoreTests.swift", "-o", str(test)], cwd=HERE, check=True)
    subprocess.run([str(test)], cwd=HERE, check=True)
if args.install:
    subprocess.run(["python3", "install.py", "--clipboard-only"], cwd=ROOT, check=True)
print(f"Built and verified: {APP}")
