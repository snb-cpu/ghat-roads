#!/bin/bash
# Builds "dist/Ghat Roads.app" for Apple Silicon Macs and zips it as dist/GhatRoads-mac-apple-silicon.zip.
# Needs only the Xcode command line tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/Ghat Roads.app"
ZIP="dist/GhatRoads-mac-apple-silicon.zip"

echo "Building (release, arm64)..."
# -file-prefix-map keeps this machine's folder names out of the binary
swift build -c release --arch arm64 -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
BIN="$(swift build -c release --arch arm64 --show-bin-path)/GhatRoads"

if [ ! -f Packaging/AppIcon.icns ]; then
    echo "Drawing the icon..."
    TMP="$(mktemp -d)"; SET="$TMP/AppIcon.iconset"; mkdir -p "$SET"
    swift Packaging/make-icon.swift "$TMP/icon.png"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$TMP/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) "$TMP/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$SET" -o Packaging/AppIcon.icns
    rm -rf "$TMP"
fi

echo "Assembling the app..."
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/GhatRoads"
strip -x "$APP/Contents/MacOS/GhatRoads"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
cp Packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# an ad-hoc signature: enough to run on Apple Silicon; it is not notarised (see "Installing" in the README)
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"

ditto -c -k --keepParent "$APP" "$ZIP"
echo "Done:"
du -sh "$APP" "$ZIP"
