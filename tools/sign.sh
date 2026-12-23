#!/bin/bash
# Signs a built app in place for distribution. Usage: tools/sign.sh APP IDENTITY
# Only signs: it never builds or runs anything from the app.
#
# Set both of these to include the extension that stops apps before they open. Without them it's left out, because
# macOS won't open an app that claims a permission its profile doesn't grant.
#   APP_PROFILE      Developer ID provisioning profile for app.oldhat.mac, with System Extension
#   BLOCKER_PROFILE  the same for app.oldhat.mac.blocker, with Endpoint Security
set -euo pipefail
APP="${1:?usage: sign.sh APP IDENTITY}" IDENTITY="${2:?usage: sign.sh APP IDENTITY}"
APP_PROFILE="${APP_PROFILE:-}" BLOCKER_PROFILE="${BLOCKER_PROFILE:-}"
EXT="$APP/Contents/Library/SystemExtensions/app.oldhat.mac.blocker.systemextension"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

sign() { # BUNDLE [ENTITLEMENTS]
  local extra=()
  [ -z "${2:-}" ] || extra=(--entitlements "$2")
  # macOS can take a moment to notice a new identity and its intermediate certificate.
  for try in 1 2 3 4; do
    codesign --force --options runtime --timestamp ${extra[@]+"${extra[@]}"} --sign "$IDENTITY" "$1" && return
    [ "$try" -lt 4 ] || return 1
    sleep 3
  done
}

# Adds a profile to a bundle and writes the entitlements it grants: who we are, plus the one permission asked for.
entitle() { # BUNDLE PROFILE BUNDLE_ID PERMISSION OUTPUT
  security cms -D -i "$2" > "$WORK/profile.plist"
  plutil -extract Entitlements xml1 -o "$WORK/granted.plist" "$WORK/profile.plist"
  local id team
  id="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$WORK/granted.plist")"
  team="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$WORK/granted.plist")"
  [ "$id" = "$team.$3" ] || { echo "The profile is for a different app, not $3" >&2; return 1; }
  [ "$(/usr/libexec/PlistBuddy -c "Print :$4" "$WORK/granted.plist" 2>/dev/null)" = true ] || { echo "The profile for $3 doesn't grant $4" >&2; return 1; }
  [ "$(plutil -extract ProvisionsAllDevices raw -o - "$WORK/profile.plist" 2>/dev/null)" = true ] || { echo "The profile for $3 isn't a Developer ID profile" >&2; return 1; }
  cp "$2" "$1/Contents/embedded.provisionprofile"
  plutil -create xml1 "$5"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $id" -c "Add :com.apple.developer.team-identifier string $team" \
    -c "Add :$4 bool true" "$5" > /dev/null
}

if [ -n "$APP_PROFILE" ] && [ -n "$BLOCKER_PROFILE" ]; then
  entitle "$EXT" "$BLOCKER_PROFILE" app.oldhat.mac.blocker com.apple.developer.endpoint-security.client "$WORK/blocker.plist"
  entitle "$APP" "$APP_PROFILE" app.oldhat.mac com.apple.developer.system-extension.install "$WORK/app.plist"
  sign "$EXT" "$WORK/blocker.plist"
  sign "$APP" "$WORK/app.plist"
elif [ -n "$APP_PROFILE$BLOCKER_PROFILE" ]; then
  echo "Set both APP_PROFILE and BLOCKER_PROFILE, or neither" >&2; exit 2
else
  echo "No provisioning profiles, so leaving out the extension that stops apps before they open"
  rm -rf "$APP/Contents/Library/SystemExtensions"
  rmdir "$APP/Contents/Library" 2>/dev/null || true
  sign "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"
