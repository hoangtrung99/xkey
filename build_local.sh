#!/bin/bash
# Builds XKey for this Mac only, signed with your Apple Development certificate:
#   ./build_local.sh [output folder]      (default: build/local)
# With several certificates, choose one with CODESIGN_IDENTITY_SHA=<SHA-1>.
# Needs the official XKey.app in /Applications (or an earlier local build) for its XKeyIM.app.
# Differences from a release: no iCloud sync (needs the author's profile), no updates (an
# official update would replace this build).
set -euo pipefail
cd "$(dirname "$0")"

OUT="${1:-build/local}"
XKEYIM=/Applications/XKey.app/Contents/Resources/XKeyIM.app
[ -d "$XKEYIM" ] || { echo "Install the official XKey.app in /Applications first: its XKeyIM.app is reused" >&2; exit 1; }
IDENTITY="${CODESIGN_IDENTITY_SHA:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
[ -n "$IDENTITY" ] || { echo "No Apple Development certificate found" >&2; exit 1; }
echo "Signing with $IDENTITY"

xcodebuild build -quiet -project XKey.xcodeproj -scheme XKey -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$OUT/dd" ARCHS="$(uname -m)" CODE_SIGNING_ALLOWED=NO

# Assembled aside, so that a failure leaves an earlier XKey.app in the output folder alone.
APP="$OUT/dd/XKey.app"
rm -rf "$APP"
ditto "$OUT/dd/Build/Products/Release/XKey.app" "$APP"
rm -rf "$APP/Contents/Resources/XKeyIM.app"
ditto "$XKEYIM" "$APP/Contents/Resources/XKeyIM.app"
/usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$APP/Contents/Info.plist"

ENTITLEMENTS="$OUT/dd/local.entitlements"
cp XKey/XKeyRelease.entitlements "$ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Delete :com.apple.developer.ubiquity-kvstore-identifier" "$ENTITLEMENTS"

sign() { codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"; }
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
for part in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app; do
    [ ! -e "$SPARKLE/Versions/B/$part" ] || sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/$part"
done
sign "$SPARKLE"
sign --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"

rm -rf "$OUT/XKey.app"
mv "$APP" "$OUT/"
echo "Built $OUT/XKey.app"
