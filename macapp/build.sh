#!/bin/bash
# Builds "IC Recorder.app" (SwiftUI + statically linked libusb) and installs it in ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"
APP="build/IC Recorder.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/AppIcon.iconset
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  -import-objc-header bridge.h -I/opt/homebrew/include \
  Sources/*.swift /opt/homebrew/lib/libusb-1.0.a \
  -framework IOKit -framework CoreFoundation -framework Security -lobjc \
  -o "$APP/Contents/MacOS/ICRecorder"
cp Info.plist "$APP/Contents/"
swift make_icon.swift build/icon1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon1024.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon1024.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
mkdir -p ~/Applications
rm -rf ~/Applications/"IC Recorder.app"
cp -R "$APP" ~/Applications/
echo "Installed ~/Applications/IC Recorder.app"
