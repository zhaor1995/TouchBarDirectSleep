#!/bin/zsh
set -eu
umask 077
exe="${0:A:h}/Touch Bar 亮度助手.app/Contents/MacOS/TouchBarControl"
[[ -x "$exe" ]] || { print -u2 '请完整解压安装包后运行亮度诊断。'; exit 1; }
dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/TouchBarDiagnostics.XXXXXXXX")
out="$dir/TouchBar-brightness.jsonl"
print '开始记录 90 秒。请让触控栏自然调暗、息屏，再轻触唤亮。'
print '记录包含亮度、调光步骤和相对时间。若看到闪烁，可记下大约是第几秒。'
print -r -- "记录文件：$out"
"$exe" --diagnose > "$out"
print '采样完成。访达将显示记录文件。'
/usr/bin/open -R "$out"
