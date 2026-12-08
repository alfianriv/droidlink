#!/bin/bash
# Build dist/DroidLink.app (+ .dmg) from the Swift package.
#
#   scripts/build-app.sh                       # ad-hoc signed, for your own Mac
#   SIGN_ID="Developer ID Application: …" \
#   NOTARY_PROFILE=droidlink scripts/build-app.sh   # signed + notarized, for sharing
#
# Env: VERSION (0.1.0), BUNDLE_ID (com.alfianriv.droidlink), BUNDLE_ADB (1)
# Needs: brew install scrcpy, brew install --cask android-platform-tools
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.1.0}"
BUNDLE_ID="${BUNDLE_ID:-com.alfianriv.droidlink}"
SIGN_ID="${SIGN_ID:--}" # "-" = ad-hoc
APP=dist/DroidLink.app
RES="$APP/Contents/Resources"

echo "• building release"
swift build -c release --arch arm64 # ponytail: Apple Silicon only; add --arch x86_64 for a universal build

rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$RES"
cp .build/release/DroidLink "$APP/Contents/MacOS/"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$(date +%Y%m%d%H%M)/" -e "s/__BUNDLE_ID__/$BUNDLE_ID/" \
    Packaging/Info.plist > "$APP/Contents/Info.plist"
[ -f Packaging/AppIcon.icns ] && cp Packaging/AppIcon.icns "$RES/"

echo "• bundling scrcpy-server"
SCRCPY_PREFIX="$(brew --prefix)"
cp "$SCRCPY_PREFIX/share/scrcpy/scrcpy-server" "$RES/"
# Server refuses to start unless the client passes its exact version.
"$SCRCPY_PREFIX/bin/scrcpy" --version | head -1 | awk '{print $2}' > "$RES/scrcpy-version"
echo "  scrcpy-server $(cat "$RES/scrcpy-version")"

if [ "${BUNDLE_ADB:-1}" = 1 ]; then
    echo "• bundling adb"
    cp -L "$(command -v adb)" "$RES/adb" # -L: the cask installs a symlink
    "$RES/adb" version | head -1
fi

echo "• signing ($SIGN_ID)"
TS=()
[ "$SIGN_ID" != "-" ] && TS=(--timestamp)
# Nested executables first, then the app. Hardened runtime is required for notarization.
[ -f "$RES/adb" ] && codesign --force --options runtime ${TS[@]+"${TS[@]}"} -s "$SIGN_ID" "$RES/adb"
codesign --force --options runtime ${TS[@]+"${TS[@]}"} -s "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"

echo "• dmg"
DMG="dist/DroidLink-$VERSION.dmg"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname DroidLink -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "• notarizing (keychain profile: $NOTARY_PROFILE)"
    codesign --force --timestamp -s "$SIGN_ID" "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
fi

echo "✓ $APP"
echo "✓ $DMG"
