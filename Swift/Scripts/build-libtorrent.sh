#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

source=Dependencies/libtorrent
for module in "$source" "$source/deps/try_signal"; do
    parent=$(dirname "$module")
    name=$(basename "$module")
    if [ ! -e "$module/.git" ] ||
        [ "$(git -C "$module" rev-parse HEAD)" != "$(git -C "$parent" rev-parse ":./$name")" ]; then
        echo "Missing or mismatched $module. See Swift/README.md for checkout instructions." >&2
        exit 1
    fi
done

export MACOSX_DEPLOYMENT_TARGET=14.0
CC="$(xcrun --find clang)"
CXX="$(xcrun --find clang++)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC CXX SDKROOT
export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-8}"
root="$PWD/.build/dependencies/$(uname -m)"
tls="$root/openssl"
mode=${QBT_SANITIZER:-release}
build="$root/$mode"
case "$mode" in
    release) flags="-O2 -DNDEBUG" ;;
    address|thread) flags="-O1 -gline-tables-only -DNDEBUG -fsanitize=$mode -fno-omit-frame-pointer" ;;
    *) echo "Unsupported sanitizer: $mode" >&2; exit 1 ;;
esac

./Scripts/build-openssl.sh "$tls"
cmake -S Scripts -B "$build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS_RELEASE="$flags" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
    -DBoost_ROOT="${BOOST_ROOT:-$(brew --prefix boost)}" \
    -DOPENSSL_ROOT_DIR="$tls" \
    -DOPENSSL_INCLUDE_DIR="$tls/include" \
    -DOPENSSL_SSL_LIBRARY="$tls/lib/libssl.a" \
    -DOPENSSL_CRYPTO_LIBRARY="$tls/lib/libcrypto.a"
echo "Building libtorrent ($mode). Compiler output: $build/build.log"
if ! cmake --build "$build" --target torrent-rasterbar > "$build/build.log" 2>&1; then
    cat "$build/build.log" >&2
    exit 1
fi
./Scripts/check-archives.sh "$build/libtorrent/libtorrent-rasterbar.a" "$tls" "$mode"
