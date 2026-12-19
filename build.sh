#!/bin/sh
# Builds build/iPhoneHID.app (the daemon) and build/ocr (OCR of an image file, used by steps.py).
# Signed with your Apple Development identity when there is one, so the Bluetooth and camera permissions survive
# rebuilds. Ad-hoc signing works too, but macOS then asks for both again after every rebuild.
# Choose the identity yourself with IPHONE_HID_SIGN=<sha1 or name>.
set -e
cd "$(dirname "$0")"
APP=build/iPhoneHID.app
mkdir -p "$APP/Contents/MacOS"
clang -fobjc-arc -O2 -Wall -Wno-unused-function -mmacosx-version-min=15.0 \
  -framework Foundation -framework CoreBluetooth -framework IOBluetooth -framework AVFoundation \
  -framework CoreMedia -framework CoreMediaIO -framework CoreVideo -framework CoreImage -framework ImageIO \
  -framework CoreGraphics -framework UniformTypeIdentifiers -framework Vision -framework CoreML \
  iphonehidd.m -o "$APP/Contents/MacOS/iphonehidd"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O ocr.swift -o build/ocr
SIGN="${IPHONE_HID_SIGN:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
KIND="Apple Development identity"
[ -n "$SIGN" ] || { SIGN=-; KIND="ad-hoc: permissions are asked again after every rebuild"; }
codesign --force --sign "$SIGN" "$APP"
echo "built $APP ($KIND)"
