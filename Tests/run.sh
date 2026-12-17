#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/touchbar-tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
for suite in Tests/*Tests.m; do
    name=$(basename "$suite" .m)
    mkdir "$work/$name"
    set -- Sources/TBEngine.m Sources/TBIntelHID.m
    if [ "$name" = IntelStartupTests ]; then
        set -- "$@" Sources/TBPanel.m Sources/TBDisplayRecovery.m -framework Cocoa
    fi
    xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics \
        -framework IOKit "$@" "$suite" -o "$work/$name/tests"
    "$work/$name/tests" "$work/$name"
done
sh Tests/IntelStartupE2E.sh
sh Tests/InstallUpgradeTests.sh
