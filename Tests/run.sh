#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/touchbar-wake-tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework CoreGraphics \
    -framework IOKit Sources/TBEngine.m Tests/WakeTests.m -o "$work/tests"
"$work/tests" "$work"
