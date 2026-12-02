#!/bin/bash
#
# Builds a private copy of MixedApp for the iOS Simulator and compiles
# patches against it through swift-ember's own pipeline. No simulator is
# booted: the patches stop after linking, before anything would be delivered.
#
#   examples/MixedApp/check.sh
#
# The tests edit sources, so they run on a copy made for this invocation and
# never touch the checkout. The copy and its DerivedData live under
# examples/MixedApp/.build and are removed afterwards; nothing is written to
# the user's own DerivedData.
#
# Both tools come from xcrun, so DEVELOPER_DIR picks the same Xcode for the
# app build, the test runner, and the compiler the tests resolve.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
mkdir -p "$HERE/.build"
WORK="$(mktemp -d "$HERE/.build/check.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The project bases Debug on ../../integrations/xcode/Ember.xcconfig, so the
# copy keeps the repository's layout around it.
COPY="$WORK/examples/MixedApp"
mkdir -p "$COPY" "$WORK/integrations/xcode"
rsync -a --exclude .build --exclude xcuserdata "$HERE/" "$COPY/"
cp "$ROOT/integrations/xcode/Ember.xcconfig" "$WORK/integrations/xcode/"

echo "xcode  $(xcrun xcodebuild -version | head -1)"
LOG="$HERE/.build/xcodebuild.log"
if ! xcrun xcodebuild -project "$COPY/MixedApp.xcodeproj" -scheme MixedApp \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$WORK/DerivedData" build > "$LOG" 2>&1; then
    grep -E 'error:' "$LOG" >&2 || tail -20 "$LOG" >&2
    echo "MixedApp did not build; the full log is $LOG" >&2
    exit 1
fi

EMBER_MIXED_APP_ROOT="$COPY" EMBER_MIXED_APP_DERIVED_DATA="$WORK/DerivedData" \
    xcrun swift test --package-path "$ROOT/Tools/swift-ember" --no-parallel \
    --filter MixedXcodeProjectTests
