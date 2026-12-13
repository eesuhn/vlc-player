#!/bin/sh
# Verifies the toolchain needed to build and run vlc-player. Exits non-zero with a fix-it hint
# for every missing requirement, so `make` stops before a confusing compiler error.
set -u

MIN_MACOS_MAJOR=14   # AVSampleBufferDisplayLayer.sampleBufferRenderer
status=0

ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
fail() { printf '  \033[31m✗\033[0m %s\n      → %s\n' "$1" "$2"; status=1; }

echo "Checking dependencies…"

if [ "$(uname -s)" = "Darwin" ]; then
    ver=$(sw_vers -productVersion)
    major=${ver%%.*}
    if [ "$major" -ge "$MIN_MACOS_MAJOR" ]; then
        ok "macOS $ver"
    else
        fail "macOS $ver is too old" "vlc-player needs macOS $MIN_MACOS_MAJOR or newer"
    fi
else
    fail "not running on macOS ($(uname -s))" "vlc-player uses AppKit/AVFoundation and only builds on macOS"
fi

if xcode-select -p >/dev/null 2>&1; then
    ok "developer tools at $(xcode-select -p)"
else
    fail "Xcode Command Line Tools not installed" "run: xcode-select --install"
fi

if command -v "${SWIFTC:-swiftc}" >/dev/null 2>&1; then
    ok "$("${SWIFTC:-swiftc}" --version 2>/dev/null | grep -m1 -o 'Swift version [0-9.]*')"
else
    fail "swiftc not found" "install the Xcode Command Line Tools: xcode-select --install"
fi

if command -v git >/dev/null 2>&1; then
    ok "git $(git --version | awk '{print $3}')"
else
    fail "git not found" "install the Xcode Command Line Tools: xcode-select --install"
fi

exit $status
