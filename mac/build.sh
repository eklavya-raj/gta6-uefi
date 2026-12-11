#!/bin/sh
# Build the native macOS .app for gta6-uefi.
set -e
cd "$(dirname "$0")/.."

CC=${CC:-clang}
APP="GTA6.app"
BUILD="mac/build"
ARCH=${ARCH:-$(uname -m)}

# the game wants matching archs; default to the host
CFLAGS="-O2 -fno-builtin -fno-common -D GTA6_NATIVE -I. -Imac -arch $ARCH"
OBJCFLAGS="-O2 -fobjc-arc -Imac -arch $ARCH"

mkdir -p "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# baked map / citizens, only rebuilt when the archives change
if [ ! -f mac/assets_map.c ] || [ map.lz -nt mac/assets_map.c ]; then
    python3 mac/gen_assets.py
fi
if [ ! -f mac/assets_people.c ] || [ people.lz -nt mac/assets_people.c ]; then
    python3 mac/gen_assets.py
fi

echo "compiling game ($ARCH)..."
$CC $CFLAGS -c mac/mac_main.c -o "$BUILD/mac_main.o"
$CC $CFLAGS -c mac/assets_map.c -o "$BUILD/assets_map.o"
$CC $CFLAGS -c mac/assets_people.c -o "$BUILD/assets_people.o"

echo "compiling window layer..."
$CC $OBJCFLAGS -c mac/mac_window.m -o "$BUILD/mac_window.o"

echo "linking $APP..."
$CC -arch "$ARCH" -o "$APP/Contents/MacOS/gta6" \
    "$BUILD/mac_main.o" "$BUILD/assets_map.o" "$BUILD/assets_people.o" "$BUILD/mac_window.o" \
    -framework Cocoa -framework CoreGraphics -framework Metal -framework QuartzCore

cp mac/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# ad-hoc signing keeps Gatekeeper/local launch happy
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "built $APP ($ARCH)"
echo "run with: open \"$APP\""
