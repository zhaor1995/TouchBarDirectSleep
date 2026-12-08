#!/bin/zsh
set -eu
cd "${0:A:h}"
source_dir=$PWD
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
name='Touch Bar 亮度助手.app'
output="TouchBarDirectSleep-$version.zip"
scratch=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/touchbar-build.XXXXXXXX")
trap '/bin/rm -rf "$scratch"' EXIT
package="$scratch/TouchBarDirectSleep-$version"
app="$package/$name"
# The same build command works inside the ZIP's Source directory.
iconset="$scratch/AppIcon.iconset"
master="Assets/AppIcon.png"
/bin/mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset" "$package/Source/Assets"
/usr/bin/plutil -lint Info.plist
/bin/cp Info.plist "$app/Contents/Info.plist"
/usr/bin/xcrun clang -arch arm64 -arch x86_64 -mmacosx-version-min=11.3 -fobjc-arc -fblocks -O2 -Wall -Wextra \
    -framework Cocoa -framework CoreGraphics -framework IOKit Sources/*.m -o "$app/Contents/MacOS/TouchBarControl"
/usr/bin/xcrun lipo "$app/Contents/MacOS/TouchBarControl" -verify_arch arm64 x86_64
for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" "$master" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina="$iconset/icon_${size}x${size}@2x.png"
    if (( size == 512 )); then
        /bin/cp "$master" "$retina"
    else
        /usr/bin/sips -z "$((size*2))" "$((size*2))" "$master" --out "$retina" >/dev/null
    fi
done
/usr/bin/iconutil -c icns -o "$app/Contents/Resources/AppIcon.icns" "$iconset"
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --all-architectures --strict "$app"
/bin/cp Install.command Uninstall.command 亮度诊断.command README.txt LICENSE "$package/"
/bin/cp Info.plist Install.command Uninstall.command 亮度诊断.command README.txt README.md LICENSE build.command "$package/Source/"
/bin/cp -R Sources Tests "$package/Source/"
/bin/cp "$master" "$package/Source/Assets/AppIcon.png"
/usr/bin/find "$package" -name .DS_Store -delete
(
    cd "$scratch"
    /usr/bin/ditto -c -k --norsrc --keepParent "${package:t}" "$output"
    /usr/bin/unzip -tq "$output"
)
/bin/mv -f "$scratch/$output" "$source_dir/../$output"
print -r -- "已生成 $source_dir/../$output"
