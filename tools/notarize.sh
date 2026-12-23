#!/bin/bash
# Has Apple notarize an app, then staples the ticket to it. Usage: tools/notarize.sh APP CREDENTIALS
# CREDENTIALS is a JSON file: {"key_id", "issuer_id", "private_key"}. It is deleted when this finishes.
set -euo pipefail
APP="${1:?usage: notarize.sh APP CREDENTIALS}" CREDENTIALS="${2:?usage: notarize.sh APP CREDENTIALS}"
umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" "$CREDENTIALS"' EXIT
field() { jq -er --arg f "$1" '.[$f]' "$CREDENTIALS"; }
KEY_ID="$(field key_id)" ISSUER_ID="$(field issuer_id)"
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$KEY_ID"; echo "::add-mask::$ISSUER_ID"; fi
field private_key > "$WORK/key.p8"
ditto -c -k --keepParent "$APP" "$WORK/app.zip"
xcrun notarytool submit "$WORK/app.zip" --key "$WORK/key.p8" --key-id "$KEY_ID" --issuer "$ISSUER_ID" \
  --wait --timeout 30m --output-format json > "$WORK/result.json" || true
jq -c '{status, id, message}' "$WORK/result.json"
[ "$(jq -r .status "$WORK/result.json")" = Accepted ] || { echo "Not notarized" >&2; exit 1; }
xcrun stapler staple -q "$APP"
spctl --assess --type execute --verbose=2 "$APP"
