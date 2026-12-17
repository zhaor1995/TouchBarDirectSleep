#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/touchbar-cli.XXXXXXXX")
agent=''
cleanup() {
    if [ -n "$agent" ]; then
        cat "$work/agent.log" >&2
        kill -KILL "$agent" 2>/dev/null || :
        wait "$agent" 2>/dev/null || :
    fi
    rm -rf "$work"
}
trap cleanup EXIT
export TB_NOTIFICATION_ID="$(printf '%s' "$work" | cksum | cut -d' ' -f1)"
export TB_TEST_ROOT="$work/state"
mkdir "$TB_TEST_ROOT"
app="$work/TouchBarControl"
xcrun clang -mmacosx-version-min=11.3 -fobjc-arc -fblocks -O2 -Wall -Wextra -Werror \
    -DNSSearchPathForDirectoriesInDomains=fixtureSupportDirectory \
    -Dsysctlbyname=fixtureModel -Ddlopen=fixtureOpen -DNSClassFromString=fixtureClass \
    -Dgetuid=fixtureUID -DCGMainDisplayID=fixtureDisplay -DCGDisplayIsAsleep=fixtureAsleep \
    -framework Cocoa -framework CoreGraphics -framework IOKit \
    Sources/*.m Tests/IntelStartupFixture.m -o "$app"

run_cli() {
    TB_MODEL="$1" TB_SCENARIO="$2" "$app" "$3" >"$work/result.json"
}
check_ready() {
    run_cli "$@" || { echo "Unexpected startup failure for $*" >&2; exit 1; }
    /usr/bin/plutil -convert xml1 -o "$work/result.plist" "$work/result.json"
    values=$(/usr/libexec/PlistBuddy -c 'Print :backend' -c 'Print :step' \
        -c 'Print :estimatedMilliNits' -c 'Print :floor' "$work/result.plist")
    if [ "$values" != "$(printf 'intel-hid\n1\n137250\n0')" ]; then
        echo "Unexpected response for $*" >&2
        cat "$work/result.json" >&2
        exit 1
    fi
}
expect_error() {
    status=0
    run_cli "$1" "$2" "$3" 2>"$work/error" || status=$?
    if [ "$status" != 1 ] || [ -s "$work/result.json" ] || ! grep -q "$4" "$work/error"; then
        echo "Expected exit 1 and diagnostic for $*" >&2
        cat "$work/error" "$work/result.json" >&2
        exit 1
    fi
}

for cmd in --check --status; do
    for family in 15 16; do
        for variant in 1 2 3 4; do
            check_ready "MacBookPro$family,$variant" active "$cmd"
        done
    done
    expect_error MacBookPro14,2 active "$cmd" 'T1'
    expect_error MacBookPro15,4 denied "$cmd" '0x'
done
check_ready MacBookPro16,4 delayed --check
expect_error MacBookPro15,2 malformed --status '报告'
for cmd in --check --status; do
    # An explicit OFF must override the HID's stale active step.
    run_cli MacBookPro15,2 off "$cmd"
    grep -q '"step":4' "$work/result.json"
    if grep -q 'estimatedMilliNits' "$work/result.json"; then exit 1; fi
    check_ready MacBookPro15,2 zero "$cmd"
    check_ready MacBookPro15,4 missing "$cmd"
done
check_ready MacBookPro15,4 active --install-probe
expect_error MacBookPro14,2 active --install-probe 'T1'
expect_error MacBookPro15,4 ambiguous --install-probe '多个'
status=0
run_cli MacBookPro15,2 denied --install-probe || status=$?
[ "$status" = 75 ] && [ ! -s "$work/result.json" ] || exit 1
[ -z "$(ls -A "$TB_TEST_ROOT")" ]

# Run the actual agent entry point in a separate process. Use an empty
# private home, private lock and per-run notification object. No launchctl.
start_agent() {
    TB_MODEL=MacBookPro15,2 TB_SCENARIO="$1" "$app" --agent >"$work/agent.log" 2>&1 &
    agent=$!
}
stop_agent() {
    kill -0 "$agent"
    "$app" --stop
    wait "$agent"
    agent=''
}
wait_for_panel() {
    attempt=0
    until [ -s "$TB_TEST_ROOT/panel" ]; do
        kill -0 "$agent"
        attempt=$((attempt+1))
        [ "$attempt" -lt 80 ] || exit 1
        sleep 0.1
    done
    grep -q '亮度校准' "$TB_TEST_ROOT/panel"
    rm "$TB_TEST_ROOT/panel"
}
mkdir "$work/home"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home"
start_agent delayed
run_cli MacBookPro15,2 denied --confirm-install
run_cli MacBookPro15,2 active --show
wait_for_panel
stop_agent
# Finder-style launch with no arguments. The first two enumeration attempts
# fail. The waiting window must turn into the real panel even in background.
TB_MODEL=MacBookPro16,1 TB_SCENARIO=delayed "$app" >"$work/agent.log" 2>&1 &
agent=$!
wait_for_panel
grep -q '正在连接' "$TB_TEST_ROOT/waiting"
stop_agent
# Conversely, even if the Terminal sees the device, a denied agent
# must fail confirmation and return its own IOKit diagnostic.
start_agent denied
expect_error MacBookPro15,2 active --confirm-install '0x'
stop_agent
[ ! -e "$TB_TEST_ROOT/TouchBarDirectSleep/BrightnessState.plist" ]
echo 'Intel CLI startup, read-only status and agent readiness tests passed.'
