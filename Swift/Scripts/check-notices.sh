#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

notices=.build/SandboxProbe.app/Contents/Resources/Licenses
for name in COPYING COPYING.GPLv2 COPYING.GPLv3 ThirdPartyNotices.md libtorrent.txt try_signal.txt OpenSSL.txt; do
    if [ ! -s "$notices/$name" ]; then
        echo "Missing bundled license or notice: $name" >&2
        exit 1
    fi
done
