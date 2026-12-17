#!/bin/sh
# Run with sh Tests/InstallUpgradeTests.sh on macOS. Only the temporary copy
# of Install.command runs. Both application binaries and launchd are fixtures.
set -eu
umask 077
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/touchbar-upgrade.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
work=$(cd "$work" && pwd -P)
name='Touch Bar 亮度助手.app'
source="$work/package/$name/Contents/MacOS"
target="$work/apps/$name/Contents/MacOS"
agent="$work/home/Library/LaunchAgents/local.touchbar-direct-sleep.plist"
state="$work/home/Library/Application Support/TouchBarDirectSleep/BrightnessState.plist"
script="$work/package/Install.command"
mkdir -p "$work/apps" "$work/home" "$work/tmp" "$source"
cp Info.plist "$source/../Info.plist"
echo fixture > "$work/package/Uninstall.command"

# Redirect every system integration point. Refuse to execute if an absolute
# installation path or live registration command survived the substitutions.
sed -e 's|^sharedApps=.*|sharedApps="$FIXTURE/apps"|' \
    -e 's|^register=.*|register="$FIXTURE/register"|' \
    -e 's|/bin/launchctl|"$FIXTURE/jobs"|g' \
    -e 's|/usr/bin/codesign|:|g' \
    -e 's|/usr/bin/open|false|g' \
    -e 's|/bin/sleep|:|g' Install.command > "$script"
grep -Fqx 'sharedApps="$FIXTURE/apps"' "$script"
grep -Fqx 'register="$FIXTURE/register"' "$script"
if grep -Eq 'launchctl|lsregister|codesign|/usr/bin/open|[[:space:]"=]/(Applications|System|Library|Users)' "$script"; then
    echo 'Installer isolation check failed' >&2
    exit 1
fi

cat > "$work/jobs" <<'EOF'
#!/bin/sh
set -eu
case "$1" in
    print)
        [ "$2" != "gui/$(id -u)" ] || exit 0
        [ -f "$FIXTURE/running" ] || exit 1
        printf 'state = running\nprogram = %s\n' "$(cat "$FIXTURE/running")"
        ;;
    bootout)
        [ -f "$FIXTURE/running" ]
        echo bootout >> "$FIXTURE/events"
        rm "$FIXTURE/running"
        # The previous process still holds the device until --stop completes.
        ;;
    bootstrap)
        program=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$3")
        [ "$program" = "$FIXTURE/apps/Touch Bar 亮度助手.app/Contents/MacOS/TouchBarControl" ]
        "$program" --agent
        echo "$program" > "$FIXTURE/running"
        ;;
    *) exit 1 ;;
esac
EOF
cat > "$work/register" <<'EOF'
#!/bin/sh
[ "$1" = -f ] && [ "$2" = "$FIXTURE/apps/Touch Bar 亮度助手.app" ]
EOF
cat > "$source/TouchBarControl" <<'EOF'
#!/bin/sh
set -eu
printf '%s %s\n' "$(cat "${0%/*}/version")" "$1" >> "$FIXTURE/events"
case "$1" in
    --install-probe)
        [ ! -f "$FIXTURE/held" ] || exit 1
        case "$FAIL_AT" in
            check) exit 1 ;;
            terminal|both) exit 75 ;;
        esac
        ;;
    --stop) [ ! -f "$FIXTURE/running" ] && rm -f "$FIXTURE/held" ;;
    --agent) touch "$FIXTURE/held" ;;
    --confirm-install) [ "$(cat "$FIXTURE/running")" = "$0" ] && [ "$FAIL_AT" != confirm ] && [ "$FAIL_AT" != both ] ;;
    --restore) echo changed > "$HOME/Library/Application Support/TouchBarDirectSleep/BrightnessState.plist" ;;
    --show) [ "$(cat "$FIXTURE/running")" = "$0" ] ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$work/jobs" "$work/register" "$source/TouchBarControl"

install_case() {
    : > "$work/events"
    result=success
    /usr/bin/env -i HOME="$work/home" TMPDIR="$work/tmp" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        FIXTURE="$work" FAIL_AT="$1" /bin/zsh -f "$script" > "$work/output" 2>&1 || result=failure
    if [ "$result" != "$2" ] || [ "$(cat "$work/events")" != "$3" ]; then
        cat "$work/output" "$work/events" >&2
        exit 1
    fi
    [ ! -e "$work/home/Library/Application Support/.local.touchbar-direct-sleep.install.lock" ]
}

echo old > "$source/version"
install_case check failure 'old --install-probe'
[ ! -e "$work/apps/$name" ] && [ ! -e "$agent" ] && [ ! -e "$work/running" ] || exit 1
install_case none success 'old --install-probe
old --stop
old --agent
old --confirm-install
old --show'
cp "$agent" "$work/prior.plist"
echo '{"intelHID":{"floor":60}}' > "$work/calibration"
cp "$work/calibration" "$state"

assert_rolled_back() {
    cmp "$work/prior.plist" "$agent"
    cmp "$work/calibration" "$state"
    [ "$(cat "$target/version")" = old ]
    [ "$(cat "$work/running")" = "$target/TouchBarControl" ]
}

echo new > "$source/version"
install_case check failure 'bootout
new --stop
new --install-probe
old --agent'
assert_rolled_back

for outcome in confirm both; do
install_case "$outcome" failure 'bootout
new --stop
new --install-probe
new --agent
new --confirm-install
bootout
new --stop
new --restore
old --agent'
assert_rolled_back
done

# A denied Terminal probe must still pass the installed agent's own check.
install_case terminal success 'bootout
new --stop
new --install-probe
new --agent
new --confirm-install
new --show'
cmp "$work/calibration" "$state"
[ "$(cat "$target/version")" = new ]
# A byte-identical installation reuses its handle only after the agent confirms it.
install_case check success 'new --confirm-install
new --show'
install_case confirm failure 'new --confirm-install
bootout
new --stop
new --install-probe
new --agent
new --confirm-install
bootout
new --stop
new --restore
new --agent'
cmp "$work/calibration" "$state"
[ "$(cat "$target/version")" = new ]
echo 'Installer probe ordering, rollback, upgrade and reuse tests passed.'
