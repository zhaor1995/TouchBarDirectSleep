#!/bin/zsh
set -eu
umask 077
label=local.touchbar-direct-sleep
domain="gui/$(id -u)"
name='Touch Bar 亮度助手.app'
library="$HOME/Library"
support="$library/Application Support/TouchBarDirectSleep"
agent="$library/LaunchAgents/$label.plist"
app="$HOME/Applications/$name"
exe="$app/Contents/MacOS/TouchBarControl"
lock="$library/Application Support/.$label.install.lock"
die() { print -u2 -r -- "$1"; exit 1; }
ident() { /usr/bin/plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null; }
(( EUID != 0 )) || die '请在安装工具的桌面账户中运行卸载程序。'
for owned in "$app" "$support" "$agent"; do [[ ! -L "$owned" ]] || die "发现符号链接，已停止卸载：$owned"; done
/usr/bin/shlock -p $$ -f "$lock" || die '另一个安装或卸载操作正在进行。'
trap '/bin/rm -f -- "$lock"' EXIT
if [[ ! -e "$app" && ! -e "$agent" && ! -e "$support" ]]; then print '当前账户未安装亮度助手。'; exit 0; fi
if [[ -e "$app" && "$(ident "$app")" != "$label.app" ]]; then die '同名应用的标识不同，卸载已停止。'; fi
if [[ -e "$agent" ]]; then
    prior=$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$agent")
    [[ "$prior" == "$exe" || "$prior" == "$support/direct-sleep" ]] || die '启动项路径不匹配，卸载已停止。'
elif /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    die '同名后台项目没有对应的安装记录。'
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
if [[ -d "$app" ]]; then /bin/rm -rf -- "$app"; fi
if [[ -d "$support" ]]; then /bin/rmdir "$support" 2>/dev/null || true; fi
print '已卸载。Touch Bar 亮度与息屏已恢复为原来的设置。'
