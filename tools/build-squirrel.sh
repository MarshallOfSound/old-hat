#!/bin/bash
# Builds Squirrel.Mac (the app updater) and its two dependencies from source, for arm64.
# Usage: tools/build-squirrel.sh <output-dir>
#
# Needs Xcode: Squirrel.Mac builds with GN and Ninja against Chromium's build files, exactly as its
# own CI does. Everything fetched is pinned: Squirrel.Mac and depot_tools by the commits below, and
# the toolchain and libraries by the revisions in Squirrel.Mac's DEPS file.
#
# Old Hat builds without this too; it then simply has no updater (see build.sh).
set -euo pipefail

SQUIRREL_REVISION=4ad097499fab49c34755981aefaa66ffcd608d71
# The depot_tools revision Squirrel.Mac's own CI uses at SQUIRREL_REVISION.
DEPOT_TOOLS_REVISION=ed9c87f6f12f6b87210e7025d4a36a5a72a2ccd4

OUT="${1:?usage: build-squirrel.sh <output-dir>}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fetch() { git init -q "$2" && git -C "$2" fetch -q --depth 1 "$1" "$3" && git -C "$2" checkout -q FETCH_HEAD; }
fetch https://github.com/Squirrel/Squirrel.Mac.git "$WORK/squirrel" "$SQUIRREL_REVISION"
fetch https://chromium.googlesource.com/chromium/tools/depot_tools.git "$WORK/depot_tools" "$DEPOT_TOOLS_REVISION"

export PATH="$WORK/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0 DEPOT_TOOLS_METRICS=0
cd "$WORK/squirrel"
cp standalone.gclient .gclient
gclient sync --no-history --shallow
# Its linker can't read the macOS 27 SDK yet, so prefer the one in the Command Line Tools when that's older.
ARGS='is_debug=false target_cpu="arm64"'
if [ "$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)" -ge 27 ]; then
  for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk; do
    [ -d "$sdk" ] || continue
    # GN reads the SDK's files as build inputs, which have to be inside the output folder.
    mkdir -p out/Release/sdk
    ln -sfn "$sdk" out/Release/sdk/MacOSX26.sdk
    ARGS='is_debug=false target_cpu="arm64" mac_sdk_path="//out/Release/sdk/MacOSX26.sdk"'
  done
fi
buildtools/mac/gn gen out/Release --args="$ARGS"
third_party/ninja/ninja -C out/Release squirrel_framework reactiveobjc_framework mantle_framework

rm -rf "$OUT"
mkdir -p "$OUT"
for name in Squirrel ReactiveObjC Mantle; do
  ditto "out/Release/$name.framework" "$OUT/$name.framework"
  # The frameworks ship Objective-C headers only. A module map lets Swift import them.
  mkdir -p "$OUT/$name.framework/Versions/A/Modules"
  printf 'framework module %s {\n  umbrella header "%s.h"\n  export *\n  module * { export * }\n}\n' "$name" "$name" \
    > "$OUT/$name.framework/Versions/A/Modules/module.modulemap"
  ln -sfn Versions/Current/Modules "$OUT/$name.framework/Modules"
done
# Their licenses go into the app's notices.
find . -maxdepth 4 \( -iname 'LICENSE*' -o -iname 'COPYING*' \) | grep -iE '^\./LICENSE|mantle|reactiveobjc' | sort | while read -r f; do
  printf '\n----------\n\n'; cat "$f"
done > "$OUT/LICENSES"
[ "$(grep -ciE 'permission is hereby granted' "$OUT/LICENSES")" -ge 3 ] || { echo "Couldn't find every license" >&2; exit 1; }
echo "$SQUIRREL_REVISION" > "$OUT/REVISION"
echo "Built Squirrel.Mac $SQUIRREL_REVISION into $OUT"
