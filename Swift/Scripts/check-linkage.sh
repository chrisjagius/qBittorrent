#!/bin/sh
set -eu

binary=${1:?Pass the path to the built probe}
libraries=$(xcrun otool -L "$binary")
minimum=$(xcrun vtool -show-build "$binary" | awk '$1 == "minos" { print $2 }')
status=0
if printf '%s\n' "$libraries" | grep -E 'lib(torrent-rasterbar|ssl|crypto|boost_).*\.dylib'; then
    echo "The engine must not depend on external dylibs." >&2
    status=1
fi
if [ "$minimum" != 14.0 ]; then
    echo "Expected macOS 14.0, found $minimum." >&2
    status=1
fi
exit "$status"
