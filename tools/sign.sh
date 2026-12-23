#!/bin/bash
# Signs a built app in place. Usage: tools/sign.sh APP IDENTITY ("-" for an ad hoc signature)
# Only signs: it never builds or runs anything from the app.
set -euo pipefail
APP="${1:?usage: sign.sh APP IDENTITY}" IDENTITY="${2:?usage: sign.sh APP IDENTITY}"
ARGS=(--force --sign "$IDENTITY")
# Not for ad hoc builds: the hardened runtime loads only frameworks from the same developer, and those have none.
[ "$IDENTITY" = - ] || ARGS+=(--options runtime --timestamp)

sign() {
  # macOS can take a moment to notice a new identity and its intermediate certificate.
  for try in 1 2 3 4; do
    codesign "${ARGS[@]}" "$1" && return
    [ "$try" -lt 4 ] || return 1
    sleep 3
  done
}

# Inside out: nested code first, then whatever contains it.
SQUIRREL="$APP/Contents/Frameworks/Squirrel.framework"
if [ -d "$SQUIRREL" ]; then
  sign "$SQUIRREL/Versions/A/Resources/ShipIt" # swaps in the new version after Old Hat quits
  for name in Mantle ReactiveObjC Squirrel; do sign "$APP/Contents/Frameworks/$name.framework"; done
fi
sign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
