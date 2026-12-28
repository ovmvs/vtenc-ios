#!/usr/bin/env bash
#
# build-ipa.sh — build the iPhone encoder app UNSIGNED and package it as an .ipa that Sideloadly /
# AltStore can re-sign with a free Apple ID on Windows.  No Apple Developer account, no Mac required
# when this runs on a cloud macOS runner.
#
# Run from the repository root (the directory that contains `vtenc/` and `project.yml`):
#
#     ./build-ipa.sh
#
# Requires: Xcode command line tools, xcodegen (`brew install xcodegen`).
# Output:   vtenc-unsigned.ipa  (Payload/vtenc.app, no signature)
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

[ -d vtenc ]        || { echo "missing vtenc/ source folder" >&2; exit 1; }
[ -f project.yml ]  || { echo "missing project.yml" >&2; exit 1; }
[ -f vtenc/splash.png ] || echo "warning: vtenc/splash.png missing - the app will ask you to import one"

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "xcodegen not found; installing with Homebrew..." >&2
    brew install xcodegen
fi

echo "== generating the Xcode project"
xcodegen generate --spec project.yml

echo "== building (unsigned)"
rm -rf build
xcodebuild \
    -project vtenc.xcodeproj \
    -scheme vtenc \
    -configuration Release \
    -sdk iphoneos \
    -derivedDataPath build \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    build

APP="build/Build/Products/Release-iphoneos/vtenc.app"
[ -d "$APP" ] || { echo "build produced no .app at $APP" >&2; exit 1; }

echo "== packaging the .ipa"
rm -rf Payload vtenc-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/
# The binary must be executable inside the archive; some zips lose that bit, and Sideloadly then
# reports "app is not signed / cannot read binary".
chmod +x "Payload/vtenc.app/vtenc"
# -X drops the Mac-specific extra attributes; the Unix permissions (the executable bit) are kept,
# and Sideloadly refuses an app whose binary lost them.
zip -qrX vtenc-unsigned.ipa Payload

echo "== done"
ls -l vtenc-unsigned.ipa
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "Payload/vtenc.app/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Print :MinimumOSVersion"   "Payload/vtenc.app/Info.plist" 2>/dev/null || true
