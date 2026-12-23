#!/bin/bash
# Builds "build/Old Hat.app" with an ad hoc signature.
#
#   VERSION     release number, e.g. 1.2.0 or 1.2.0-beta.1 (default 0.0.0)
#   BUILD       build number (default 1)
#   REPOSITORY  owner/name of the GitHub repository it updates itself from; leave unset for development builds
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-0.0.0}" BUILD="${BUILD:-1}" REPOSITORY="${REPOSITORY:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]] || { echo "Not a release number: $VERSION" >&2; exit 2; }
# SwiftUI's macros ship with Xcode, not the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build -c release
APP="build/Old Hat.app"
mkdir -p build
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN="$(swift build -c release --show-bin-path)"
cp "$BIN/OldHat" "$APP/Contents/MacOS/"
# The system extension that stops apps before they open. It works only once sign.sh has added Apple's permission.
EXT="$APP/Contents/Library/SystemExtensions/app.oldhat.mac.blocker.systemextension"
mkdir -p "$EXT/Contents/MacOS"
cp "$BIN/OldHatBlocker" "$EXT/Contents/MacOS/app.oldhat.mac.blocker"
cp Resources/Sources.json LICENSE THIRD_PARTY_NOTICES "$APP/Contents/Resources/"
# Compiles the layered icon, so macOS can draw it in light, dark, clear and tinted styles.
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon --platform macosx \
  --minimum-deployment-target 26.0 --output-partial-info-plist build/icon.plist --errors --output-format human-readable-text > build/icon.log \
  || { cat build/icon.log >&2; exit 1; }
[ -f "$APP/Contents/Resources/Assets.car" ] || { cat build/icon.log >&2; echo "The icon didn't compile" >&2; exit 1; }
# SwiftPM records the minimum OS as the SDK version, and macOS picks the app's look from that.
SDK=$(xcrun --sdk macosx --show-sdk-version)
for program in "$APP/Contents/MacOS/OldHat" "$EXT/Contents/MacOS/app.oldhat.mac.blocker"; do
  vtool -set-build-version macos 26.0 "$SDK" -replace -output "$program" "$program" 2>/dev/null
  # Debug symbols name the folder the app was built in.
  strip -S -x "$program" 2>/dev/null
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Blocker-Info.plist "$EXT/Contents/Info.plist"
for info in "$APP/Contents/Info.plist" "$EXT/Contents/Info.plist"; do
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$info"
  plutil -replace CFBundleVersion -string "$BUILD" "$info"
done
[ -z "$REPOSITORY" ] || plutil -insert OldHatRepository -string "$REPOSITORY" "$APP/Contents/Info.plist"
codesign --force --options runtime --sign - "$EXT" 2>/dev/null
codesign --force --options runtime --sign - "$APP" 2>/dev/null
echo "Built $APP $VERSION ($BUILD)"
