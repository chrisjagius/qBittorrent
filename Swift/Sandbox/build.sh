#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
xcrun swift build -c release --product SandboxProbe -Xswiftc -warnings-as-errors
bin=$(xcrun swift build -c release --show-bin-path)
app=.build/SandboxProbe.app
mkdir -p "$app/Contents/MacOS"
cp Sandbox/Info.plist "$app/Contents/"
cp "$bin/SandboxProbe" "$app/Contents/MacOS/"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --entitlements Sandbox/Probe.entitlements "$app"
codesign --verify --strict "$app"
