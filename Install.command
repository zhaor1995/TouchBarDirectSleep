#!/bin/zsh
set -eu
umask 077
bundle=${0:A:h}
name='Touch Bar 亮度助手.app'
label=local.touchbar-direct-sleep
domain="gui/$(id -u)"
library="$HOME/Library"
personalApps="$HOME/Applications"
sharedApps="/Applications"
register="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
support="$library/Application Support/TouchBarDirectSleep"
agents="$library/LaunchAgents"
agent="$agents/$label.plist"
personalApp="$personalApps/$name"
sharedApp="$sharedApps/$name"
relativeExe="Contents/MacOS/TouchBarControl"
sourceApp="$bundle/$name"
sourceExe="$sourceApp/Contents/MacOS/TouchBarControl"
lock="$library/Application Support/.$label.install.lock"
die() { print -u2 -r -- "$1"; exit 1; }
loaded() { /bin/launchctl print "$domain/$label" >/dev/null 2>&1; }
running() {
    /bin/launchctl print "$domain/$label" 2>/dev/null |
        /usr/bin/awk -v expected="$1" '
            /^[[:space:]]*state = running$/ { active = 1 }
            /^[[:space:]]*program = / { sub(/^[[:space:]]*program = /, ""); program = $0 }
            END { exit !(active && program == expected) }'
}
wait_unloaded() {
    local attempt
    for attempt in {1..60}; do
        loaded || return 0
        /bin/sleep 0.25
    done
    ! loaded
}
bootstrap_agent() {
    # bootout can return before launchd releases the job label. Even print
    # can temporarily report the service missing while bootstrap returns EIO.
    local attempt detail=''
    for attempt in {1..60}; do
        if ! loaded; then
            if detail=$(/bin/launchctl bootstrap "$domain" "$agent" 2>&1); then return 0; fi
        fi
        /bin/sleep 0.25
    done
    print -u2 -r -- "登录项未能注册。$detail"
    return 1
}
wait_running() {
    local attempt
    for attempt in {1..20}; do
        if running "$1"; then
            /bin/sleep 1
            running "$1" && return 0
        fi
        /bin/sleep 0.2
    done
    return 1
}
register_and_show() {
    if [[ -x "$register" ]] && "$register" -f "$app"; then
        "$exe" --show
    else
        # Opening the installed bundle also registers it with Launch Services.
        /usr/bin/open "$app"
    fi
}
ident() { /usr/bin/plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null; }

(( EUID != 0 )) || die '请在自己的 Mac 桌面账户中双击安装。'
/bin/launchctl print "$domain" >/dev/null 2>&1 || die '请登录桌面后再安装。'
case "$(/usr/sbin/sysctl -n hw.model)" in
    MacBookPro17,1) ;;
    Mac14,7) print 'M2 款可试用，安装后请验证是否能直接息屏和唤亮。' ;;
    *) die '本版适用于配有触控栏的 13 英寸 M1 或 M2 MacBook Pro。' ;;
esac
[[ "$(ident "$sourceApp")" == "$label.app" ]] || die '请完整解压 ZIP 后再运行安装程序。'
/usr/bin/codesign --verify --strict "$sourceApp" || die '应用完整性检查失败。'
"$sourceExe" --check || die '当前系统无法提供本版需要的触控栏亮度接口。'
/bin/mkdir -p "$agents" "$library/Application Support"
/usr/bin/shlock -p $$ -f "$lock" || die '另一个安装或卸载操作正在进行。'
scratch=''
cleanup() {
    if [[ -n "$scratch" ]]; then /bin/rm -rf -- "$scratch"; fi
    /bin/rm -f -- "$lock"
}
trap cleanup EXIT
# Keep the shared app visible to Finder and the system app launcher. If another
# account owns this name or the directory is read-only, install for this user.
apps="$personalApps"
if [[ -w "$sharedApps" && ! -L "$sharedApp" ]] &&
   { [[ ! -e "$sharedApp" ]] || { [[ -O "$sharedApp" ]] && [[ "$(ident "$sharedApp")" == "$label.app" ]]; }; }; then
    apps="$sharedApps"
fi
/bin/mkdir -p "$apps"
app="$apps/$name"
exe="$app/$relativeExe"
for owned in "$app" "$agent" "$support"; do [[ ! -L "$owned" ]] || die "发现符号链接，已停止安装：$owned"; done
if [[ -e "$app" && "$(ident "$app")" != "$label.app" ]]; then die "同名应用已占用安装位置：$app"; fi
wasLoaded=0
if loaded; then
    [[ -f "$agent" ]] || die '已载入同名启动项，找不到它的配置。'
    wasLoaded=1
fi
prior=''
if [[ -e "$agent" ]]; then
    prior=$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$agent")
    [[ "$prior" == "$personalApp/$relativeExe" || "$prior" == "$sharedApp/$relativeExe" || "$prior" == "$support/direct-sleep" ]] || die '检测到其他程序占用同名启动项。'
fi
if [[ "$prior" == "$exe" ]] && [[ -d "$app" ]] && /usr/bin/diff -qr "$sourceApp" "$app" >/dev/null && running "$exe"; then
    register_and_show || die '未能打开已安装的应用。'
    print '当前版本正在运行，已打开亮度面板。'
    exit 0
fi
scratch=$(/usr/bin/mktemp -d "$apps/.touchbar-upgrade.XXXXXXXX")
/usr/bin/ditto "$sourceApp" "$scratch/$name"
/usr/bin/codesign --verify --strict "$scratch/$name"
draft="$scratch/new.plist"
/usr/bin/plutil -create xml1 "$draft"
/usr/bin/plutil -insert Label -string "$label" "$draft"
/usr/bin/plutil -insert ProgramArguments -json '[]' "$draft"
/usr/bin/plutil -insert ProgramArguments.0 -string "$exe" "$draft"
/usr/bin/plutil -insert ProgramArguments.1 -xml '<string>--agent</string>' "$draft"
/usr/bin/plutil -insert RunAtLoad -bool YES "$draft"
/usr/bin/plutil -insert KeepAlive -xml '<dict><key>SuccessfulExit</key><false/></dict>' "$draft"
/usr/bin/plutil -insert LimitLoadToSessionType -string Aqua "$draft"
/usr/bin/plutil -lint "$draft"
[[ ! -f "$agent" ]] || /bin/cp -p "$agent" "$scratch/old.plist"
savedFiles=('Uninstall.command' '恢复系统息屏.command')
for f in "${savedFiles[@]}"; do
    [[ ! -L "$support/$f" ]] || die "已有文件是符号链接：$f"
    [[ ! -f "$support/$f" ]] || /bin/cp -p "$support/$f" "$scratch/$f"
done
stopped=0
newApp=0
newPlist=0
newJob=0
agentStage=""
changedSupport=0
snapshot=0
rollback() {
    set +e
    print -u2 '安装未完成，正在恢复原来的安装状态。'
    if (( newJob )); then
        /bin/launchctl bootout "$domain/$label"
        wait_unloaded || print -u2 '新版登录项仍在退出，恢复时会继续等待。'
    fi
    if (( newApp )); then
        "$exe" --stop
        if (( newJob )); then "$exe" --restore; fi
        /bin/rm -rf -- "$app"
    fi
    [[ ! -d "$scratch/old.app" ]] || /bin/mv "$scratch/old.app" "$app"
    if [[ -n "$agentStage" ]]; then /bin/rm -f -- "$agentStage"; fi
    if (( newPlist )); then
        if [[ -f "$scratch/old.plist" ]]; then /bin/cp -p "$scratch/old.plist" "$agent"; else /bin/rm -f "$agent"; fi
    fi
    if (( changedSupport )); then
        for f in "${savedFiles[@]}"; do
            if [[ -f "$scratch/$f" ]]; then /bin/cp -p "$scratch/$f" "$support/$f"; else /bin/rm -f "$support/$f"; fi
        done
    fi
    if (( snapshot )); then
        if [[ -f "$scratch/old.state" ]]; then /bin/cp -p "$scratch/old.state" "$support/BrightnessState.plist"; else /bin/rm -f "$support/BrightnessState.plist"; fi
    fi
    if (( stopped && wasLoaded )) && [[ -x "$prior" ]]; then
        if ! bootstrap_agent || ! wait_running "$prior"; then
            print -u2 -r -- "原启动文件已恢复，暂未验证旧版运行。请重新登录或从备份目录检查：$scratch"
            /bin/rm -f -- "$lock"
            return 1
        fi
    fi
    cleanup
}
trap rollback EXIT
trap 'exit 1' HUP INT TERM
if (( wasLoaded )); then
    /bin/launchctl bootout "$domain/$label"
    stopped=1
    wait_unloaded || die '旧后台项目未能在 15 秒内退出。'
fi
"$sourceExe" --stop || die '原有亮度助手未能退出。'
[[ ! -f "$support/BrightnessState.plist" ]] || /bin/cp -p "$support/BrightnessState.plist" "$scratch/old.state"
snapshot=1
if [[ -e "$app" ]]; then
    [[ -O "$app" && ! -L "$app" && "$(ident "$app")" == "$label.app" ]] || die '目标位置的应用不属于当前账户。'
    /bin/mv "$app" "$scratch/old.app"
fi
# -n with the parent as destination prevents a concurrent install from
# replacing a bundle that appeared after the initial ownership check.
/bin/mv -n "$scratch/$name" "$apps/"
[[ ! -e "$scratch/$name" ]] || die '目标位置已被占用，请重试。'
newApp=1
agentStage=$(/usr/bin/mktemp "$agents/.$label.XXXXXXXX")
/bin/cp -p "$draft" "$agentStage"
/bin/mv -f "$agentStage" "$agent"
newPlist=1
/bin/mkdir -p "$support"
changedSupport=1
for f in "${savedFiles[@]}"; do /bin/cp -p "$bundle/Uninstall.command" "$support/$f"; done
bootstrap_agent || die '未能注册新版登录项。'
newJob=1
wait_running "$exe" || die '新版后台进程未能持续运行。'
register_and_show || die '亮度面板未能打开。'
trap cleanup EXIT
trap - HUP INT TERM
if [[ "$prior" == "$support/direct-sleep" ]]; then
    /bin/rm -f -- "$support/direct-sleep" "$support/direct-sleep.m"
fi
# Only retire the earlier per-user copy if the old job actually pointed at it.
if [[ "$app" != "$personalApp" && "$prior" == "$personalApp/$relativeExe" &&
      -d "$personalApp" && ! -L "$personalApp" && -O "$personalApp" &&
      "$(ident "$personalApp")" == "$label.app" ]]; then
    "$register" -u "$personalApp" >/dev/null 2>&1 || true
    /bin/rm -rf -- "$personalApp"
fi
print -r -- "安装成功：$app。可以从启动台打开“Touch Bar 亮度助手”。"
