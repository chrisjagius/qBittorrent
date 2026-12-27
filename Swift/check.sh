#!/bin/sh
set -eu

cd "$(dirname "$0")"
case "${1:-release}" in
    release|address|thread) export QBT_SANITIZER="${1:-release}" ;;
    *) echo "Usage: $0 [release|address|thread]" >&2; exit 1 ;;
esac
xcrun swift-format lint --strict --recursive Package.swift Sources Tests Sandbox
./Scripts/build-libtorrent.sh
if [ "$QBT_SANITIZER" != release ]; then
    # On Darwin TSan can report reused errno storage across unrelated
    # tests. Exercise overlapping sessions explicitly within LifecycleTests.
    set --
    if [ "$QBT_SANITIZER" = thread ]; then set -- --no-parallel; fi
    xcrun swift test "$@" --scratch-path ".build/$QBT_SANITIZER" --sanitize "$QBT_SANITIZER" \
        -Xswiftc -warnings-as-errors -Xcxx -Werror
    exit 0
fi
xcrun swift build --configuration release -Xswiftc -warnings-as-errors -Xcxx -Werror
bin=$(xcrun swift build --configuration release --show-bin-path)
./Scripts/check-linkage.sh "$bin/SandboxProbe"
./Scripts/check-linkage.sh "$bin/verify-migration"
"$bin/verify-migration" --help > /dev/null
xcrun swift test -Xswiftc -warnings-as-errors -Xcxx -Werror
