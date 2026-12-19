#!/bin/sh
# One-time setup on a Mac; safe to run again. Installs libimobiledevice (Homebrew) and Pillow (in .venv), builds the
# daemon, then prints what is left to do. Touches no phone and asks for no permission.
set -e
cd "$(dirname "$0")"
[ "$(uname)" = Darwin ] || { echo "needs a Mac"; exit 1; }
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ] || { echo "needs macOS 15 or newer"; exit 1; }
xcrun --find swiftc >/dev/null 2>&1 || { echo "needs Apple's command line tools. Run: xcode-select --install   then run this again"; exit 1; }
if ! command -v idevice_id >/dev/null; then
  command -v brew >/dev/null || { echo "needs Homebrew (https://brew.sh), then run this again"; exit 1; }
  brew install libimobiledevice
fi
[ -x .venv/bin/python ] || python3 -m venv .venv
.venv/bin/python -m pip install -q --disable-pip-version-check -r requirements.txt
./build.sh
echo "loading text recognition (the first time on a Mac: up to 2 minutes)"
IMG="$(mktemp -d)/sample.png"
.venv/bin/python -c "import sys; from iphone_hid import sample_image; sample_image(sys.argv[1])" "$IMG"
build/ocr "$IMG" accurate cpu | grep -q Continue && echo "text recognition works" || echo "text recognition failed: docs/NOTES.md, Screen"
rm -rf "$(dirname "$IMG")"
echo
./iphone doctor || true
