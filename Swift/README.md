# Native macOS torrent core

This Swift package builds independently of the Qt application in [the repository root](../README.md).
The first release target is a macOS client with a Swift 6 application core and libtorrent 2.1.
Phase 0 provides profile path handling, tests and local checks. It has no engine or GUI yet.

## Getting started

Use Xcode with Swift 6.2 or newer and the bundled `swift-format`. The provisional deployment target is macOS 14.
Open [Package.swift](Package.swift) in Xcode or run this from the repository root.

```sh
./Swift/check.sh
```

This runs the same checks as [Swift CI](../.github/workflows/ci_swift.yaml). It lints the manifest, sources and tests, builds the library in Release and runs the tests in Debug. Compiler warnings fail both builds.
No Homebrew packages, running client, external network or real torrent profile are needed for these checks.

For a focused test cycle, run these commands from `Swift/`.

```sh
xcrun swift test --filter ProfilePathsTests
xcrun swift-format format --in-place --recursive Package.swift Sources Tests
./check.sh
```

The formatter uses Xcode's defaults. Run it after refactoring and review its diff. The check script does not edit source files.

## Project guide

- [Engineering standards](AGENTS.md) cover test-driven development, native APIs, safety and commits.
- [Implementation plan](IMPLEMENTATION_PLAN.md) tracks the milestones and records how to verify each one.
- [ProfilePaths](Sources/TorrentCore/ProfilePaths.swift) derives metadata and resume locations from a caller-supplied directory. It neither creates directories nor grants access to them.
- [Profile isolation tests](Tests/TorrentCoreTests/ProfilePathsTests.swift) demonstrate a temporary profile root and parameterized tests.
