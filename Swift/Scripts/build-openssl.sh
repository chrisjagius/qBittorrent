#!/bin/sh
set -eu

# Build static TLS libraries for the same deployment target as libtorrent.
version=3.5.10
digest=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
archive="openssl-$version.tar.gz"
prefix=${1:?Pass an absolute install directory}
recipe=$(shasum -a 256 "$0" | cut -d ' ' -f 1)
stamp="$recipe $SDKROOT $MACOSX_DEPLOYMENT_TARGET $("$CC" --version | head -1)"
if [ -f "$prefix/lib/libcrypto.a" ] && [ -f "$prefix/lib/libssl.a" ] &&
    [ -f "$prefix/include/openssl/ssl.h" ] && [ -f "$prefix/LICENSE.txt" ] &&
    [ -f "$prefix/.version" ] && [ "$(cat "$prefix/.version")" = "$stamp" ]; then
    exit 0
fi

cd "$(dirname "$0")/.."
mkdir -p .build/dependencies
cd .build/dependencies
source=$(mktemp -d "$PWD/openssl.XXXXXXXX")
trap 'rm -rf "$source"' EXIT
if [ ! -f "$archive" ]; then
    curl --fail --location --proto '=https' --retry 3 --silent --show-error \
        "https://github.com/openssl/openssl/releases/download/openssl-$version/$archive" \
        --output "$source/download"
    printf '%s  %s\n' "$digest" "$source/download" | shasum --algorithm 256 --check
    mv "$source/download" "$archive"
else
    printf '%s  %s\n' "$digest" "$archive" | shasum --algorithm 256 --check
fi

tar -xzf "$archive" --strip-components 1 -C "$source"
cd "$source"
echo "Building OpenSSL $version for macOS $MACOSX_DEPLOYMENT_TARGET"
./Configure "darwin64-$(uname -m)" --prefix="$prefix" --openssldir=/etc/ssl \
    no-shared no-dso no-module no-autoload-config no-tests no-apps no-docs \
    "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
make -s -j "${CMAKE_BUILD_PARALLEL_LEVEL:-8}" build_libs
make -s install_dev
cp LICENSE.txt "$prefix/LICENSE.txt"
echo "$stamp" > "$prefix/.version"
