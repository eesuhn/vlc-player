#!/bin/sh
# Builds the mkvplayer binary from Sources/ with the system Swift toolchain.
set -e
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -module-cache-path build/ModuleCache -swift-version 5 -o build/mkvplayer Sources/*.swift 2>&1 | grep -v xcrun_db || true
test -x build/mkvplayer
