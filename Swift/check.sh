#!/bin/sh
set -eu

cd "$(dirname "$0")"
xcrun swift-format lint --strict --recursive Package.swift Sources Tests
xcrun swift build --configuration release -Xswiftc -warnings-as-errors
xcrun swift test -Xswiftc -warnings-as-errors
