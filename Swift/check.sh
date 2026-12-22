#!/bin/sh
set -eu

cd "$(dirname "$0")"
if ! pkg-config --exact-version=2.1.3 libtorrent-rasterbar; then
    echo "The bridge requires libtorrent-rasterbar 2.1.3 and pkg-config. See Swift/README.md." >&2
    exit 1
fi
xcrun swift-format lint --strict --recursive Package.swift Sources Tests Sandbox
xcrun swift build --configuration release -Xswiftc -warnings-as-errors -Xcxx -Werror
xcrun swift test -Xswiftc -warnings-as-errors -Xcxx -Werror
