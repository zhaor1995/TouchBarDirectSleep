#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/touchbar-tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
for suite in Tests/*Tests.m; do
    name=$(basename "$suite" .m)
    mkdir "$work/$name"
    xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics \
        -framework IOKit Sources/TBEngine.m Sources/TBIntelHID.m "$suite" -o "$work/$name/tests"
    "$work/$name/tests" "$work/$name"
done
