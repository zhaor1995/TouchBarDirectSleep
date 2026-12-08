#!/bin/zsh
set -eu
umask 077
label=local.touchbar-direct-sleep
domain="gui/$(id -u)"
name='Touch Bar 亮度助手.app'
library="$HOME/Library"
support="$library/Application Support/TouchBarDirectSleep"
agent="$library/LaunchAgents/$label.plist"
personalApp="$HOME/Applications/$name"
sharedApp="/Applications/$name"
relativeExe="Contents/MacOS/TouchBarControl"
register="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
lock="$library/Application Support/.$label.install.lock"
die() { print -u2 -r -- "$1"; exit 1; }
ident() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null; }
(( EUID != 0 )) || die '请在安装工具的桌面账户中运行卸载程序。'
for owned in "$support" "$agent"; do [[ ! -L "$owned" ]] || die "发现符号链接，已停止卸载：$owned"; done
/usr/bin/shlock -p $$ -f "$lock" || die '另一个安装或卸载操作正在进行。'
trap '/bin/rm -f -- "$lock"' EXIT
# The current account's launch agent records which app this install owns.
app="$personalApp"
if [[ -e "$agent" ]]; then
    prior=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$agent")
    case "$prior" in
        "$sharedApp/$relativeExe") app="$sharedApp" ;;
        "$personalApp/$relativeExe"|"$support/direct-sleep") ;;
        *) die '启动项路径不匹配，卸载已停止。' ;;
    esac
elif /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    die '同名后台项目没有对应的安装记录。'
fi
if [[ ! -e "$app" && ! -e "$agent" && ! -e "$support" ]]; then print '当前账户未安装亮度助手。'; exit 0; fi
# A shared installation can be replaced by an administrator or another user.
# Never run or delete that replacement; use the copy in this package to restore.
exe=''
if [[ -d "$app" && ! -L "$app" && -O "$app" && "$(ident "$app")" == "$label.app" ]]; then
    exe="$app/$relativeExe"
fi
if /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then /bin/launchctl bootout "$domain/$label"; fi
helper="$exe"
if [[ ! -x "$helper" && -f "$support/BrightnessState.plist" ]]; then
    fallback="${0:A:h}/$name"
    [[ "$(ident "$fallback")" == "$label.app" ]] && /usr/bin/codesign --verify --strict "$fallback" || die '请从完整分享包运行卸载，以恢复已保存的系统亮度设置。'
    helper="$fallback/Contents/MacOS/TouchBarControl"
fi
if [[ -x "$helper" ]]; then
    "$helper" --stop || die '亮度助手尚未关闭，请再次运行卸载。'
    "$helper" --restore || die '系统未确认亮度设置已恢复。已保留应用和恢复记录，可再次运行卸载。'
elif [[ -x "$support/direct-sleep" ]]; then
    "$support/direct-sleep" --wake || true
fi
/bin/rm -f -- "$agent" "$support/BrightnessState.plist" "$support/app-instance.lock" "$support/direct-sleep" "$support/direct-sleep.m" "$support/Uninstall.command" "$support/恢复系统息屏.command"
if [[ -n "$exe" && -d "$app" && ! -L "$app" && -O "$app" && "$(ident "$app")" == "$label.app" ]]; then
    "$register" -u "$app" >/dev/null 2>&1 || true
    /bin/rm -rf -- "$app"
fi
if [[ -d "$support" ]]; then /bin/rmdir "$support" 2>/dev/null || true; fi
print '已卸载。Touch Bar 亮度与息屏已恢复为原来的设置。'
