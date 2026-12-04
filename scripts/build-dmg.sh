#!/bin/bash
# Build a universal (Apple Silicon + Intel) hpdrive.app and package it in a .dmg.
# Usage: scripts/build-dmg.sh [version]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo 0.0.0)}"
OUT=.build/release
APP="$OUT/hpdrive.app"
MIN_MACOS=13.0
rm -rf "$OUT"; mkdir -p "$OUT" "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> Compiling ($VERSION)"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" Sources/*.swift -o "$OUT/hpdrive-$arch"
done
lipo -create "$OUT/hpdrive-arm64" "$OUT/hpdrive-x86_64" -output "$APP/Contents/MacOS/hpdrive"

echo "==> Icon"
swift scripts/make-icon.swift "$OUT/icon.png" 2>/dev/null
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$OUT/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$OUT/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>hpdrive</string>
  <key>CFBundleIdentifier</key><string>io.github.farhanlhsn.hpdrive</string>
  <key>CFBundleName</key><string>hpdrive</string>
  <key>CFBundleDisplayName</key><string>hpdrive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST

echo "==> Signing (ad-hoc)"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"

echo "==> Disk image"
STAGE="$OUT/dmg"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/How to install.txt" <<TXT
hpdrive $VERSION: your Android phone in Finder, over USB.

1. Drag hpdrive into the Applications folder.
2. Open hpdrive from Applications. Click OK when it says it is installed.
   If macOS says it cannot verify the app: open System Settings >
   Privacy & Security, scroll down, click "Open Anyway", then open hpdrive again.
3. Plug in your phone, unlock it, choose "File transfer" and tap "Allow".
   The phone appears in Finder's sidebar under Locations.

To uninstall: open hpdrive again and click Uninstall, then move it to the Trash.
More: https://github.com/farhanlhsn/hpdrive
TXT
DMG="$OUT/hpdrive-$VERSION.dmg"
hdiutil create -quiet -volname "hpdrive $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
echo "==> $DMG"
