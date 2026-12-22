#!/bin/sh
set -eu

engine=${1:?Pass the path to the engine archive}
tls=${2:?Pass the OpenSSL prefix}
mode=${3:?Pass release, address or thread}
for archive in "$engine" "$tls/lib/libssl.a" "$tls/lib/libcrypto.a"; do
    versions=$(xcrun otool -l "$archive" | awk '$1 == "minos" { print $2 }' | sort -u)
    if [ "$versions" != "14.0" ]; then
        echo "Unexpected macOS deployment target in $archive: $versions" >&2
        exit 1
    fi
done

case "$mode" in
    address) symbol='___asan_init' ;;
    thread) symbol='___tsan_init' ;;
    release) exit 0 ;;
    *) exit 1 ;;
esac
if ! xcrun nm -u "$engine" | grep -q "$symbol"; then
    echo "Missing $mode sanitizer instrumentation in $engine" >&2
    exit 1
fi
