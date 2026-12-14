#!/bin/bash
# Builds SonyMode.app with Xcode Command Line Tools only (no full Xcode needed).
# Usage: ./build.sh            -> build/SonyMode.app
#        ./build.sh install    -> also copies it to /Applications and starts it
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "Swift compiler not found. Install Command Line Tools: xcode-select --install" >&2
    exit 1
fi

APP=build/SonyMode.app
rm -rf build
mkdir -p "$APP/Contents/MacOS"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
for ARCH in arm64 x86_64; do
    xcrun swiftc -O -swift-version 5 \
        -sdk "$SDK" -target "$ARCH-apple-macos13.0" \
        -framework AppKit -framework IOBluetooth \
        Sources/*.swift -o "build/SonyMode-$ARCH"
done
lipo -create build/SonyMode-arm64 build/SonyMode-x86_64 -output "$APP/Contents/MacOS/SonyMode"
rm build/SonyMode-arm64 build/SonyMode-x86_64

cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Done: $(pwd)/$APP"

if [[ "${1:-}" == "install" ]]; then
    pkill -x SonyMode 2>/dev/null || true
    rm -rf /Applications/SonyMode.app
    cp -R "$APP" /Applications/
    open /Applications/SonyMode.app
    echo "Installed to /Applications and launched."
fi
