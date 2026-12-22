# Native macOS torrent core

The Swift 6 package builds independently of the [Qt client](../README.md).
Phase 1 supports offline identity parsing and a loopback-only libtorrent probe. General torrent management and a desktop UI are later milestones.

## Requirements

Use Xcode with Swift 6.2 or newer and the bundled `swift-format`. The package targets macOS 14 and builds for the host architecture (arm64 or x86_64). Local verification covers Apple Silicon on macOS 27.3.

Install CMake 3.24 or newer, Ninja and Boost headers (1.83 or newer with CMake configuration files). The scripts also use Git, curl, Perl, Make and the macOS command line tools. From the repository root, run the following commands.

```sh
brew install cmake ninja boost
git submodule update --init --depth 1 -- Swift/Dependencies/libtorrent
git -C Swift/Dependencies/libtorrent submodule update --init --depth 1 -- deps/try_signal
./Swift/check.sh
```

Only the nested `try_signal` checkout is required. Repeat both Git commands after switching to a different engine revision. Set `BOOST_ROOT` to a Boost installation prefix to use headers outside Homebrew. No Homebrew libtorrent or OpenSSL installation is required.

## Building the dependencies

The check and sandbox scripts build dependencies automatically. Before using SwiftPM directly or opening the package in Xcode, run `./Swift/Scripts/build-libtorrent.sh` from the repository root. Repeat after clearing `Swift/.build` or changing dependencies. The first build downloads the [OpenSSL 3.5.10 source archive](Scripts/build-openssl.sh) and verifies its SHA-256 digest before extraction. Cached sources, static archives and per-configuration compiler logs live under `Swift/.build/dependencies`. Set `CMAKE_BUILD_PARALLEL_LEVEL` to limit parallel compilation (default 8).

The [CMake project](Scripts/CMakeLists.txt) builds libtorrent 2.1.3 with Apple Clang, C++20, ABI 2, static OpenSSL and header-only Boost. WebTorrent is disabled. The [Swift manifest](Package.swift) links the archives directly and compiles the bridge with the generated `bridge.rsp` file containing libtorrent's public definitions and header paths. The Qt build remains independent.

The build uses the macOS SDK routing header and applies a [listener ID fix](Scripts/atomic-listener-id.patch) to a private copy of a libtorrent header. The submodule stays clean. When updating libtorrent, review both workarounds, the header digest and the bridge version checks. When updating OpenSSL, verify the new release digest and update [third-party notices](ThirdPartyNotices.md). Rerun all checks and the signed probe after either change.

## Run the checks

From the repository root, run `./Swift/check.sh`. This lints Swift sources with Apple's defaults, builds Release, inspects deployment targets and linkage, and runs Debug tests. Warnings in the Swift package and C++ bridge fail the check. [CI](../.github/workflows/ci_swift.yaml) also runs both sanitizers and the signed test host.

For a focused cycle, run these commands from `Swift/`.

```sh
xcrun swift test --filter IdentityTests
xcrun swift test --filter TransferTests
xcrun swift-format format --in-place --recursive Package.swift Sources Tests Sandbox
./check.sh
```

The [transfer test](Tests/TorrentEngineTests/TransferTests.swift) generates a private 1 MiB fixture in a new temporary directory. The receiving session requests half the pieces, pauses, flushes a checkpoint and shuts down. A fresh native session restores the completed pieces before connecting, then the test compares every output byte. Discovery is disabled. Only explicit TCP connections to 127.0.0.1 are allowed. Tests require neither public peers nor a real torrent profile.

From `Swift/`, run the sanitizers separately. Each builds an instrumented libtorrent and Swift package in its own directory. OpenSSL stays uninstrumented. Thread Sanitizer runs separate tests serially to avoid interference from reused thread-local storage. The [lifecycle test](Tests/TorrentEngineTests/LifecycleTests.swift) starts four sessions concurrently in every configuration.

```sh
./check.sh address
./check.sh thread
```

## Sandbox probe

Run from `Swift/`. The script signs a local app ad hoc. Set `CODE_SIGN_IDENTITY` to use a development identity. Rebuilding can change the ad hoc signature, so use the same build for a complete bookmark test.

```sh
./Sandbox/build.sh
probe=.build/SandboxProbe.app/Contents/MacOS/SandboxProbe
"$probe"
```

The default run transfers inside the sandbox container. Use `"$probe" --choose` to select a disposable folder in the macOS open panel. Alternatively, use the following sequence to pass a temporary directory from another process and test restoration after relaunch. Pipe the implicit bookmark directly to the probe. It grants folder access and must stay private.

```sh
folder=$(mktemp -d)
xcrun swift Sandbox/Grant.swift "$folder" | "$probe" --receive
"$probe" --restore
"$probe" --forget
rmdir "$folder"
```

For a volume test, use an empty folder on a disposable disk image. After a successful restore, remove write permission on that folder, expect a failed restore, then reinstate permission and check recovery. Eject the image and verify that another restore fails without mounting it. Run `--forget` to remove the stored bookmark. See [Apple's sandbox file access guide](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox).

## Architecture

- [TorrentCore](Sources/TorrentCore) owns application policy and profile paths.
- [TorrentEngine](Sources/TorrentEngine) exposes Swift values and owns each native session on a serial executor. One consumer drains events. Each bounded wait releases the executor between polls so shutdown and cancellation can proceed.
- [CLibtorrent](Sources/CLibtorrent) contains the C++ boundary. It copies [borrowed alerts](https://www.libtorrent.org/reference-Session.html) before another drain. Returned Core Foundation data is retained for Swift. C++ exceptions stay inside the bridge.
- [ProbeSupport](Sources/ProbeSupport) shares the generated fixture between tests and the sandbox host. The transfer path accepts the synthetic single-file layout only. Restore validates the identity and piece count and imports only the completed-piece bitmap. Existing user resume files need a separate compatibility importer.
- [Engineering standards](AGENTS.md) and the [implementation plan](IMPLEMENTATION_PLAN.md) track development and verification.
