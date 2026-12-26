#!/bin/bash

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELECTOR="$ROOT/scripts/select-simulator-device.sh"
failures=0

expect() {
    local name="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        printf '  PASS  %s\n' "$name"
    else
        printf '  FAIL  %s -- expected %s, got %s\n' "$name" "$expected" "$actual" >&2
        failures=$((failures + 1))
    fi
}

# Xcode betas can expose several runtime images with the same display version.
# Empty duplicate headings preceded the populated one on the machine that
# found this regression.
actual="$(bash "$SELECTOR" 27.0 <<'DEVICES'
== Devices ==
-- iOS 26.5 --
    iPhone 17 Pro (AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA) (Shutdown)
-- iOS 27.0 --
-- iOS 27.0 --
-- iOS 27.0 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
)"
expect "duplicate runtime headings" \
    "2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A" "$actual"

actual="$(bash "$SELECTOR" 27.0 <<'DEVICES'
== Devices ==
-- iOS 26.5 --
    iPhone 17 Pro (AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA) (Shutdown)
-- iOS 27.0 --
    iPad Pro (BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB) (Shutdown)
    iPhone 17 Pro (CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC) (Shutdown)
DEVICES
)"
expect "requested version and iPhone kind" \
    "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC" "$actual"

actual="$(bash "$SELECTOR" 27.0 <<'DEVICES'
== Devices ==
-- iOS 26.5 --
    iPhone 17 Pro (AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA) (Shutdown)
DEVICES
)"
expect "missing requested runtime" "" "$actual"

# select-xcode.sh reads the installed Xcodes and the Swift version in each.
# Real ones cannot be arranged into the shapes that broke CI, so these tests
# build fake ones: an app with Contents/Developer, the Swift version recorded
# beside it, and a Contents/version.plist when the build number matters. A fake
# xcrun first on PATH reports that recorded version for whatever DEVELOPER_DIR
# it is handed, so nothing here touches a real toolchain. It answers
# --show-sdk-version and simctl the same way, from files set_simulators records,
# and logs every simctl call so a test can tell when none should have happened.
SELECT_XCODE="$ROOT/scripts/select-xcode.sh"
fake_root="$(mktemp -d)" || exit 1
trap 'rm -rf "$fake_root"' EXIT
mkdir -p "$fake_root/bin"
export SIMCTL_LOG="$fake_root/simctl-calls"
cat > "$fake_root/bin/xcrun" <<'XCRUN'
#!/bin/bash
if [ "$1" = simctl ]; then
    echo call >> "${SIMCTL_LOG:-/dev/null}"
    cat "$DEVELOPER_DIR/devices" 2>/dev/null || exit 1
    exit 0
fi
if [ "$*" = "--sdk iphonesimulator --show-sdk-version" ]; then
    cat "$DEVELOPER_DIR/sdk-version" 2>/dev/null || exit 1
    exit 0
fi
version="$(cat "$DEVELOPER_DIR/swift-version" 2>/dev/null)"
[ -n "$version" ] || exit 1
echo "Apple Swift version $version (swiftlang-6.4.2.1.1 clang-2100.0.24.11)"
XCRUN
chmod +x "$fake_root/bin/xcrun"

# make_app <applications-dir> <app-name> <swift-version> [build-version]
# Without a build version no version.plist is written, which is the shape of
# an Xcode this script cannot classify.
make_app() {
    local app="$1/$2.app" build="${4:-}"
    mkdir -p "$app/Contents/Developer"
    printf '%s\n' "$3" > "$app/Contents/Developer/swift-version"
    if [ -n "$build" ]; then
        cat > "$app/Contents/version.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>$2</string>
	<key>ProductBuildVersion</key>
	<string>$build</string>
</dict>
</plist>
PLIST
    fi
}

# set_simulators <developer-dir> <sdk-version> -- devices read from stdin.
# What the fake xcrun answers for --show-sdk-version and simctl.
set_simulators() {
    printf '%s\n' "$2" > "$1/sdk-version"
    cat > "$1/devices"
}

# run_selector <arg>... -- runs the real script against the fixtures above
run_selector() {
    EMBER_APPLICATIONS_DIR="$apps" PATH="$fake_root/bin:$PATH" \
        bash "$SELECT_XCODE" "$@" 2>/dev/null
}

# The composition of the xcode-27 image that failed CI: 27.2 and the 27.3 beta
# ship the same Swift, the beta is newer, its build number ends in a letter,
# and the image also links the two names the beta goes by.
apps="$fake_root/xcode-27"
make_app "$apps" Xcode_27.0 6.4.0 27A9275
make_app "$apps" Xcode_27.2 6.4.2 27B52
make_app "$apps" Xcode_27.3_beta 6.4.2 27C5020n
ln -s Xcode_27.3_beta.app "$apps/Xcode_27.3.app"
ln -s Xcode_27.3_beta.app "$apps/Xcode_27.3.0.app"

expect "newest release beside a beta with the same Swift" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector)"
expect "oldest is the release, not the beta" \
    "$apps/Xcode_27.0.app/Contents/Developer" "$(run_selector --oldest)"
expect "--list keeps the beta" \
    "1" "$(run_selector --list | grep -c 'Xcode_27.3_beta.app/Contents/Developer')"

# A beta that is merely newer than every release must not win either.
apps="$fake_root/newer-beta"
make_app "$apps" Xcode_27.2 6.4.2 27B52
make_app "$apps" Xcode_27.3_beta 6.5.0 27C5020n
expect "release wins when the beta's Swift is newer" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector)"

apps="$fake_root/older-beta"
make_app "$apps" Xcode_27.0_beta 6.2.3 27A5020n
make_app "$apps" Xcode_27.1 6.4.0 27A9275
expect "--oldest skips a beta that is older than every release" \
    "$apps/Xcode_27.1.app/Contents/Developer" "$(run_selector --oldest)"

# Releases that end in a letter or carry four digits. Reading the build number
# as "a letter means beta" would drop both of these.
apps="$fake_root/letter-release"
make_app "$apps" Xcode_27.0 6.2.3 27A266a
make_app "$apps" Xcode_27.1_beta 6.4.2 27C5020n
expect "release build ending in a letter" \
    "$apps/Xcode_27.0.app/Contents/Developer" "$(run_selector)"

apps="$fake_root/four-digit-release"
make_app "$apps" Xcode_27.0 6.2.3 27A9275
make_app "$apps" Xcode_27.1_beta 6.4.2 27C5020n
expect "release build with four digits" \
    "$apps/Xcode_27.0.app/Contents/Developer" "$(run_selector)"

# A machine with only a beta still gets an answer.
apps="$fake_root/only-beta"
make_app "$apps" Xcode_27.3_beta 6.4.2 27C5020n
expect "a beta alone is still selected" \
    "$apps/Xcode_27.3_beta.app/Contents/Developer" "$(run_selector)"
expect "a beta alone is still the oldest" \
    "$apps/Xcode_27.3_beta.app/Contents/Developer" "$(run_selector --oldest)"

# 26.0 is below the floor, so the beta is the only way to meet it.
apps="$fake_root/floor-beta-only"
make_app "$apps" Xcode_26.0 6.2.0 26A300
make_app "$apps" Xcode_27.3_beta 6.4.2 27C5020n
expect "a beta is used when it alone meets the floor" \
    "$apps/Xcode_27.3_beta.app/Contents/Developer" "$(run_selector)"

# Unknown is not beta: an Xcode whose build number cannot be read stays usable.
apps="$fake_root/no-plist"
make_app "$apps" Xcode_27.2 6.4.2
make_app "$apps" Xcode_27.3_beta 6.4.2 27C5020n
expect "an Xcode without version.plist is not a beta" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector)"

# --with-simulator: the xcode-27 image also shipped the 27.3 RC (build 27C47)
# with no iOS 27.3 runtime, and an RC's build number is shaped like a
# release's, so the selector asks simctl what can actually boot rather than
# inferring it from versions.
apps="$fake_root/rc-without-runtime"
make_app "$apps" Xcode_27.2 6.4.2 27B52
set_simulators "$apps/Xcode_27.2.app/Contents/Developer" 27.2 <<'DEVICES'
== Devices ==
-- iOS 27.2 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
make_app "$apps" Xcode_27.3 6.4.3 27C47
set_simulators "$apps/Xcode_27.3.app/Contents/Developer" 27.3 <<'DEVICES'
== Devices ==
-- iOS 27.2 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
expect "the RC without its runtime still wins the plain selection" \
    "$apps/Xcode_27.3.app/Contents/Developer" "$(run_selector)"
rm -f "$SIMCTL_LOG"
run_selector > /dev/null
expect "no simctl call without --with-simulator" \
    "no" "$([ -e "$SIMCTL_LOG" ] && echo yes || echo no)"
expect "--with-simulator skips the RC without a runtime" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector --with-simulator)"
expect "simctl was asked under --with-simulator" \
    "yes" "$([ -e "$SIMCTL_LOG" ] && echo yes || echo no)"

# Once the image gains the missing runtime, the RC is simply the newest.
set_simulators "$apps/Xcode_27.3.app/Contents/Developer" 27.3 <<'DEVICES'
== Devices ==
-- iOS 27.2 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
-- iOS 27.3 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
expect "--with-simulator takes the RC once its runtime is there" \
    "$apps/Xcode_27.3.app/Contents/Developer" "$(run_selector --with-simulator)"

# An iPad alone is not a phone this SDK can boot, so the RC is still skipped.
set_simulators "$apps/Xcode_27.3.app/Contents/Developer" 27.3 <<'DEVICES'
== Devices ==
-- iOS 27.3 --
    iPad Pro (BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB) (Shutdown)
DEVICES
expect "an iPad alone does not make the cut" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector --with-simulator)"

# Nothing left that can boot: the plain selection stands, with the reason on
# stderr, and the exit code leaves the verdict to the caller.
set_simulators "$apps/Xcode_27.2.app/Contents/Developer" 27.2 <<'DEVICES'
== Devices ==
-- iOS 27.3 --
    iPad Pro (BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB) (Shutdown)
DEVICES
stderr_file="$fake_root/selector-stderr"
rm -f "$stderr_file"
actual="$(EMBER_APPLICATIONS_DIR="$apps" PATH="$fake_root/bin:$PATH" \
    bash "$SELECT_XCODE" --with-simulator 2>"$stderr_file")"
status=$?
expect "fallback keeps the plain selection" \
    "$apps/Xcode_27.3.app/Contents/Developer" "$actual"
expect "fallback still succeeds" "0" "$status"
expect "fallback explains once, on stderr" "1" "$(sed -n '$=' "$stderr_file")"

# The beta filter applies to --with-simulator too: a newer beta that has its
# own runtime must not win over an older release.
apps="$fake_root/beta-with-runtime"
make_app "$apps" Xcode_27.2 6.4.2 27B52
set_simulators "$apps/Xcode_27.2.app/Contents/Developer" 27.2 <<'DEVICES'
== Devices ==
-- iOS 27.2 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
make_app "$apps" Xcode_27.3_beta 6.5.0 27C5020n
set_simulators "$apps/Xcode_27.3_beta.app/Contents/Developer" 27.3 <<'DEVICES'
== Devices ==
-- iOS 27.3 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
expect "--with-simulator skips a beta that has the runtime" \
    "$apps/Xcode_27.2.app/Contents/Developer" "$(run_selector --with-simulator)"

# The floor applies too: an Xcode below it, with a phone to boot, loses to a
# qualifying one without any.
apps="$fake_root/floor-beats-simulator"
make_app "$apps" Xcode_26.0 6.2.0 26A300
set_simulators "$apps/Xcode_26.0.app/Contents/Developer" 26.0 <<'DEVICES'
== Devices ==
-- iOS 26.0 --
    iPhone 17 Pro (2A3A5E1C-D455-42F9-9DC1-B1FDD94BA59A) (Shutdown)
DEVICES
make_app "$apps" Xcode_26.2 6.2.3 26C52
set_simulators "$apps/Xcode_26.2.app/Contents/Developer" 26.2 <<'DEVICES'
== Devices ==
-- iOS 26.2 --
    iPad Pro (BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB) (Shutdown)
DEVICES
expect "--with-simulator keeps the floor over a bootable phone" \
    "$apps/Xcode_26.2.app/Contents/Developer" "$(run_selector --with-simulator)"

if [ "$failures" -ne 0 ]; then
    echo "$failures script test(s) failed" >&2
    exit 1
fi
echo "25 script tests passed"
