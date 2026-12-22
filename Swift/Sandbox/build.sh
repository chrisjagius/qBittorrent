#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export QBT_SANITIZER=release
./Scripts/build-libtorrent.sh
xcrun swift build -c release --product SandboxProbe -Xswiftc -warnings-as-errors -Xcxx -Werror
bin=$(xcrun swift build -c release --show-bin-path)
app=.build/SandboxProbe.app
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$app/Contents/MacOS" "$licenses"
cp ../COPYING ../COPYING.GPLv2 ../COPYING.GPLv3 ThirdPartyNotices.md "$licenses/"
cp Dependencies/libtorrent/LICENSE "$licenses/libtorrent.txt"
cp Dependencies/libtorrent/deps/try_signal/LICENSE "$licenses/try_signal.txt"
cp ".build/dependencies/$(uname -m)/openssl/LICENSE.txt" "$licenses/OpenSSL.txt"
cp Sandbox/Info.plist "$app/Contents/"
cp "$bin/SandboxProbe" "$app/Contents/MacOS/"
./Scripts/check-linkage.sh "$app/Contents/MacOS/SandboxProbe"
./Scripts/check-notices.sh
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --entitlements Sandbox/Probe.entitlements "$app"
codesign --verify --strict "$app"
