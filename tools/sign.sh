#!/bin/bash
# Signs a built app in place for distribution. Usage: tools/sign.sh APP IDENTITY
# Only signs: it never builds or runs anything from the app.
set -euo pipefail
APP="${1:?usage: sign.sh APP IDENTITY}" IDENTITY="${2:?usage: sign.sh APP IDENTITY}"
# macOS can take a moment to notice a new identity and its intermediate certificate.
for try in 1 2 3 4; do
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP" && break
  [ "$try" -lt 4 ] || exit 1
  sleep 3
done
codesign --verify --deep --strict --verbose=2 "$APP"
