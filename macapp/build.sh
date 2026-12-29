#!/bin/bash
# Builds "IC Recorder.app" as a universal binary (Apple silicon + Intel) and installs it in
# ~/Applications. libusb is built from its pinned source release and linked statically, so
# neither building nor running the app needs Homebrew.
set -euo pipefail
cd "$(dirname "$0")"

LIBUSB_VERSION=1.0.30
LIBUSB_SHA256=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
MIN_MACOS=14.0
ARCHS=(arm64 x86_64)
DEPS="$PWD/.deps"
APP="build/IC Recorder.app"

# ---- libusb, one static library per architecture (cached in .deps) ----
# ac_cv_func_pipe2=no: newer SDKs declare pipe2(), but it only exists on macOS 27+; using it
# would make the app fail to launch on older systems (including every Intel Mac).
build_libusb() {
  local arch=$1 prefix="$DEPS/libusb-$LIBUSB_VERSION-$arch"
  [ -f "$prefix/lib/libusb-1.0.a" ] && return
  local tarball="$DEPS/libusb-$LIBUSB_VERSION.tar.bz2"
  if [ ! -f "$tarball" ]; then
    mkdir -p "$DEPS"
    echo "Downloading libusb $LIBUSB_VERSION"
    curl -fsSL -o "$tarball.tmp" \
      "https://github.com/libusb/libusb/releases/download/v$LIBUSB_VERSION/libusb-$LIBUSB_VERSION.tar.bz2"
    echo "$LIBUSB_SHA256  $tarball.tmp" | shasum -a 256 -c - >/dev/null \
      || { echo "libusb checksum mismatch" >&2; rm -f "$tarball.tmp"; exit 1; }
    mv "$tarball.tmp" "$tarball"
  fi
  echo "Building libusb for $arch"
  local src="$DEPS/src-$arch"
  rm -rf "$src" && mkdir -p "$src"
  tar -xjf "$tarball" -C "$src" --strip-components 1
  (cd "$src" && ./configure --quiet --host="$arch-apple-darwin" --prefix="$prefix" \
      --disable-shared --enable-static \
      ac_cv_func_pipe2=no \
      CC="clang -arch $arch" \
      CFLAGS="-O2 -mmacosx-version-min=$MIN_MACOS -Werror=unguarded-availability-new" >/dev/null \
    && make -s -j"$(sysctl -n hw.ncpu)" >/dev/null && make -s install >/dev/null)
  rm -rf "$src"
}

# ---- app ----
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/AppIcon.iconset
for arch in "${ARCHS[@]}"; do
  build_libusb "$arch"
  prefix="$DEPS/libusb-$LIBUSB_VERSION-$arch"
  echo "Compiling app for $arch"
  swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" \
    -import-objc-header bridge.h -I"$prefix/include" \
    Sources/*.swift "$prefix/lib/libusb-1.0.a" \
    -framework IOKit -framework CoreFoundation -framework Security -lobjc \
    -o "build/ICRecorder-$arch"
done
lipo -create "${ARCHS[@]/#/build/ICRecorder-}" -output "$APP/Contents/MacOS/ICRecorder"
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
echo "Installed ~/Applications/IC Recorder.app ($(lipo -archs "$APP/Contents/MacOS/ICRecorder"))"
