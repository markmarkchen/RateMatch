#!/bin/bash
# Builds the universal app and zips it for a GitHub release: build/RateMatch-<version>.zip, with its SHA-256.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-app.sh --universal
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
ZIP="build/RateMatch-$VERSION.zip"
rm -f "$ZIP"
# ditto keeps the code signature intact (zip may not).
ditto -c -k --sequesterRsrc --keepParent build/RateMatch.app "$ZIP"
lipo -archs build/RateMatch.app/Contents/MacOS/RateMatch
shasum -a 256 "$ZIP"
