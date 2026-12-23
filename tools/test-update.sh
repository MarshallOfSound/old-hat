#!/bin/bash
# Updates one test build to another for real, through Squirrel.Mac. Usage: tools/test-update.sh
# Build with ./build.sh and the updater first. The copies have their own bundle ID, settings and list of apps, so
# this never touches an installed Old Hat.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -d "build/Old Hat.app/Contents/Frameworks/Squirrel.framework" ] || { echo "Build with the updater first" >&2; exit 2; }
ID=app.oldhat.updatetest
WORK="$(cd "$(mktemp -d)" && pwd -P)"
SERVER=
cleanup() {
  [ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null || true
  pkill -f "^$WORK/" 2>/dev/null || true
  launchctl remove "$ID.ShipIt" 2>/dev/null || true
  rm -rf "$WORK" "$HOME/Library/Caches/$ID.ShipIt" "$HOME/Library/Caches/$ID" "$HOME/Library/HTTPStorages/$ID"
  defaults delete "$ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
AT="http://localhost:$PORT"

copy() { # VERSION FOLDER [SIGNED AS]
  mkdir -p "$2"
  ditto "build/Old Hat.app" "$2/Old Hat.app"
  local info="$2/Old Hat.app/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "$ID" "$info"
  plutil -replace CFBundleShortVersionString -string "$1" "$info"
  plutil -replace OldHatReleases -string "$AT/releases.json" "$info"
  plutil -replace OldHatDownloads -string "$AT/" "$info"
  plutil -replace NSAppTransportSecurity -json '{"NSAllowsLocalNetworking":true}' "$info"
  plutil -replace LSEnvironment -json "{\"OLDHAT_HOME\":\"$WORK/home\",\"OLDHAT_SCAN\":\"$WORK/apps\"}" "$info"
  # A stand-in for the Developer ID check: Squirrel wants the new version to meet the old one's requirement.
  plutil -replace SignedAs -string "${3:-us}" "$info"
  codesign --force --sign - -r="designated => identifier \"$ID\" and info [SignedAs] = \"${3:-us}\"" "$2/Old Hat.app" 2>/dev/null
}
offer() { # VERSION CONTENTS_VERSION [SIGNED AS]
  rm -rf "$WORK/new" "$WORK/site"; mkdir -p "$WORK/site"
  copy "$2" "$WORK/new" "${3:-us}"
  ditto -c -k --keepParent "$WORK/new/Old Hat.app" "$WORK/site/OldHat.zip"
  tools/update_feed.py "$1" "$WORK/site/OldHat.zip" "$AT/OldHat.zip" > "$WORK/site/update.json"
  echo "[{\"tag_name\":\"v$1\",\"draft\":false,\"prerelease\":false,\"assets\":[{\"name\":\"update.json\",\"browser_download_url\":\"$AT/update.json\"}]}]" > "$WORK/site/releases.json"
}
installed() { plutil -extract CFBundleShortVersionString raw "$WORK/app/Old Hat.app/Contents/Info.plist" 2>/dev/null || echo missing; }
running() { pgrep -f "^$WORK/app/Old Hat.app/Contents/MacOS/OldHat" || true; }
start() { rm -rf "$WORK/app"; copy "$1" "$WORK/app"; open -g "$WORK/app/Old Hat.app"; for _ in $(seq 40); do [ -z "$(running)" ] || return 0; sleep 0.25; done; echo "The test copy didn't open" >&2; exit 1; }
stop() { local p; p="$(running)"; [ -z "$p" ] || kill $p; for _ in $(seq 40); do [ -n "$(running)" ] || return 0; sleep 0.25; done; }

mkdir -p "$WORK/home" "$WORK/apps" "$WORK/site"
python3 -c 'import functools, http.server as h, sys; h.ThreadingHTTPServer(("localhost", int(sys.argv[1])), functools.partial(h.SimpleHTTPRequestHandler, directory=sys.argv[2])).serve_forever()' "$PORT" "$WORK/site" > "$WORK/server.log" 2>&1 &
SERVER=$!
disown

echo "1. A beta updates to the finished version and opens again"
offer 1.0.0 1.0.0
start 1.0.0-beta.1
OLD="$(running)"
for _ in $(seq 80); do NEW="$(running)"; [ "$(installed)" = 1.0.0 ] && [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && break; sleep 0.5; done
[ "$(installed)" = 1.0.0 ] && [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] || { echo "FAILED: $(installed), running: ${NEW:-no}"; cat "$WORK/server.log"; cat "$HOME/Library/Caches/$ID.ShipIt/"*.log 2>/dev/null | tail -20; exit 1; }
codesign --verify --deep --strict "$WORK/app/Old Hat.app"
stop

refused() { # expects the download, then no change even after quitting
  : > "$WORK/server.log"; start 1.0.0
  for _ in $(seq 60); do grep -q 'OldHat.zip' "$WORK/server.log" && break; sleep 0.25; done
  grep -q 'OldHat.zip' "$WORK/server.log" || { echo "FAILED: never downloaded it"; exit 1; }
  sleep 5; [ -n "$(running)" ] || { echo "FAILED: it quit"; exit 1; }
  stop; sleep 5
  [ "$(installed)" = 1.0.0 ] || { echo "FAILED: installed $(installed)"; exit 1; }
}
echo "2. An older app offered as a new version is refused"
offer 1.1.0 0.9.0
refused
echo "3. An app signed by someone else is refused"
offer 1.1.0 1.1.0 them
refused
echo "All passed"
