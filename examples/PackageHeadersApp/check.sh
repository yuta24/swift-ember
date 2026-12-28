#!/bin/bash
#
# Builds a private copy of PackageHeadersApp for the iOS Simulator and
# compiles patches against it through swift-ember's own pipeline. No
# simulator is booted: the patches stop after linking, before anything would
# be delivered.
#
#   examples/PackageHeadersApp/check.sh
#
# The project depends on RemoteKit as a remote package. The copy turns
# RemoteKit into a bare git repository of its own and points the project at
# it with a file:// URL, so resolving it needs no network. The tests edit
# sources, so they run on that copy and never touch the checkout. The copy and
# its DerivedData live under examples/PackageHeadersApp/.build and are removed
# afterwards; nothing is written to the user's own DerivedData.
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
COPY="$WORK/examples/PackageHeadersApp"
mkdir -p "$COPY" "$WORK/integrations/xcode"
rsync -a --exclude .build --exclude xcuserdata --exclude RemoteKit "$HERE/" "$COPY/"
cp "$ROOT/integrations/xcode/Ember.xcconfig" "$WORK/integrations/xcode/"

# Every git command names its repository, so none of them can reach the
# checkout this script lives in.
REMOTE="$WORK/remote/RemoteKit.git"
rsync -a "$HERE/RemoteKit/" "$WORK/remote/RemoteKit/"
git init -q --bare --template= -b main "$REMOTE"
git --git-dir="$REMOTE" --work-tree="$WORK/remote/RemoteKit" add -A
git --git-dir="$REMOTE" --work-tree="$WORK/remote/RemoteKit" \
    -c user.name=swift-ember -c user.email=swift-ember@example.invalid -c commit.gpgsign=false \
    commit -q -m "RemoteKit"
sed -i '' "s|file:///EMBER_REMOTE_KIT_REPOSITORY|file://$REMOTE|" \
    "$COPY/PackageHeadersApp.xcodeproj/project.pbxproj"

echo "xcode  $(xcrun xcodebuild -version | head -1)"
LOG="$HERE/.build/xcodebuild.log"
if ! xcrun xcodebuild -project "$COPY/PackageHeadersApp.xcodeproj" -scheme PackageHeadersApp \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$WORK/DerivedData" build > "$LOG" 2>&1; then
    grep -E 'error:' "$LOG" >&2 || tail -20 "$LOG" >&2
    echo "PackageHeadersApp did not build; the full log is $LOG" >&2
    exit 1
fi

# A suite whose environment did not arrive is skipped, and a run of only
# skipped tests still exits 0, so the log is checked as well.
TESTLOG="$HERE/.build/swift-test.log"
EMBER_PACKAGE_HEADERS_ROOT="$COPY" EMBER_PACKAGE_HEADERS_DERIVED_DATA="$WORK/DerivedData" \
    xcrun swift test --package-path "$ROOT/Tools/swift-ember" --no-parallel \
    --filter PackageHeadersProjectTests 2>&1 | tee "$TESTLOG"
if grep -q "skipped" "$TESTLOG"; then
    echo "PackageHeadersProjectTests were skipped; the full log is $TESTLOG" >&2
    exit 1
fi
# A filter that matches fewer tests than the suite has, or none, also exits 0.
EXPECTED=2
if ! grep -Eq "Test run with $EXPECTED tests? .*passed" "$TESTLOG"; then
    echo "expected $EXPECTED PackageHeadersProjectTests to run and pass; the full log is $TESTLOG" >&2
    exit 1
fi
