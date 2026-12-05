#!/bin/bash
# Builds build/RateMatch.app (release, ad-hoc signed) and build/ratematch-probe. Needs only the Command Line Tools.
# --universal: the app for Apple silicon and Intel Macs in one binary (for releases).
set -euo pipefail
cd "$(dirname "$0")/.."
UNIVERSAL=0
if [[ "${1:-}" == "--universal" ]]; then UNIVERSAL=1; fi

swift build -c release --product RateMatch
swift build -c release --product ratematch-probe
BIN="$(swift build -c release --show-bin-path)"

APP=build/RateMatch.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [[ $UNIVERSAL == 1 ]]; then
    INTEL=x86_64-apple-macosx14.0
    swift build -c release --product RateMatch --triple "$INTEL"
    lipo -create "$BIN/RateMatch" "$(swift build -c release --triple "$INTEL" --show-bin-path)/RateMatch" \
        -output "$APP/Contents/MacOS/RateMatch"
else
    cp "$BIN/RateMatch" "$APP/Contents/MacOS/RateMatch"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
# The icon is drawn by scripts/make-icon.swift; regenerate it only when the drawing changes.
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp "$BIN/ratematch-probe" build/ratematch-probe

# Ad-hoc signature, no hardened runtime. macOS keys the Music permission to the signature, so it may ask
# again after a rebuild.
codesign --force --sign - "$APP"
codesign --verify "$APP"

echo "Built $APP and build/ratematch-probe"
echo "Run it with: open $APP"
