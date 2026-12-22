# Native macOS torrent core

The Swift 6 package builds independently of the [Qt client](../README.md).
The headless session manages multiple torrents and retrieves magnet metadata through libtorrent. It runs entirely on loopback. Persistence, wider networking and the native desktop UI are later milestones.

## Requirements

Use Xcode with Swift 6.2 or newer and the bundled `swift-format`. Install the shared Homebrew build of libtorrent-rasterbar 2.1.3 in the standard prefix for your Mac.

```sh
brew install libtorrent-rasterbar pkgconf
pkg-config --modversion libtorrent-rasterbar
```

The [manifest](Package.swift) uses the Homebrew include and library paths for the host architecture. It mirrors the C++20 target's required definitions from `pkg-config --cflags libtorrent-rasterbar`, including shared linking, ABI 2, Boost.Asio and OpenSSL support. Homebrew supplies the transitive dependencies. The package uses local search flags and is intended to build in this workspace.

Homebrew's unversioned formula may advance. The check script and C++ headers require 2.1.3, and session creation checks the loaded library version. Before changing the pin, compare the formula's definitions, rebuild with matching headers and libraries, and rerun the transfer and sanitizer checks. CI deliberately fails on a different version.

The local package targets the build Mac's major OS version, with a floor of 14. The tested Homebrew library has a minimum OS version of 27.0. Supporting older macOS releases requires a compatible engine build and verification on those systems.

## Run the checks

From the repository root, run `./Swift/check.sh`. This lints Swift sources with Apple's defaults, builds Release and runs Debug tests. Swift and C++ warnings fail the check. [CI](../.github/workflows/ci_swift.yaml) also builds and runs the signed test host.

For a focused cycle, run these commands from `Swift/`.

```sh
xcrun swift test --filter SessionTests
xcrun swift test --filter ManagedTests
xcrun swift test --filter IdentityTests
xcrun swift test --filter TransferTests
xcrun swift-format format --in-place --recursive Package.swift Sources Tests Sandbox
./check.sh
```

The [transfer test](Tests/TorrentEngineTests/TransferTests.swift) generates a private 1 MiB fixture in a new temporary directory. The receiving session requests half the pieces, pauses, flushes a checkpoint and shuts down. A fresh native session restores the completed pieces before connecting, then the test compares every output byte. Discovery is disabled. Only explicit TCP connections to 127.0.0.1 are allowed. Tests require neither public peers nor a real torrent profile.

Run the sanitizers separately. These checks instrument code built by SwiftPM. They do not instrument the prebuilt Homebrew library.

```sh
xcrun swift test --scratch-path .build/address --sanitize address --filter 'SessionTests|ManagedTests|LifecycleTests|TransferTests'
xcrun swift test --scratch-path .build/thread --sanitize thread --filter 'SessionTests|ManagedTests|LifecycleTests|TransferTests'
```

## Headless session

Import `TorrentCore` and `TorrentEngine` and create a `TorrentSession.loopback()`. The [integration tests](Tests/TorrentEngineTests/ManagedTests.swift) show the complete lifecycle with local peers.

1. Give each transfer its own empty, private directory. Keep exclusive access until the transfer is removed or the session shuts down. The adapter checks directory identity and rejects symlinks, traversal and occupied paths at admission. It cannot prevent another process from replacing files after admission.
2. Call `add(_:to:stopped:)` with torrent bytes or a magnet. Either full hash of a hybrid reserves the same session-local ID. Duplicate adds fail without merging trackers. A stopped torrent retains its queue slot.
3. Use one consumer to call `nextEvent()` continuously. Each call applies the next accepted engine event. Read `snapshot` for queue-ordered transfers followed by finished items. Progress is sampled and coalesced. A session-wide failure, including native alert overflow, is reported explicitly. Cancel the consumer to interrupt a read.
4. Use `perform(_:on:)` for lifecycle commands, explicit peer connections, tracker replacement, file priorities and per-torrent rate limits. Use the file's reported index because padding files are hidden. Use `move(_:_:)` for queue changes. A magnet waits for metadata validation before requesting pieces.
5. Removal keeps content. Call `shutdown()` to end the session and join native threads. Session state is in memory only.

Only TCP peers on 127.0.0.1 and explicitly configured loopback UDP trackers are supported. Imported tracker lists, web seeds and peer hints are discarded. DHT, local discovery, port mapping and peer exchange remain disabled. The non-private test fixture supports peer metadata exchange.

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

- [TorrentCore](Sources/TorrentCore) owns the [session actor](Sources/TorrentCore/TorrentSession.swift), [engine contract](Sources/TorrentCore/SessionEngine.swift), queue policy, snapshots and profile paths.
- [TorrentEngine](Sources/TorrentEngine) implements the contract through a [Swift adapter](Sources/TorrentEngine/ManagedEngine.swift) owned by the session on its [serial executor](https://developer.apple.com/documentation/swift/serialexecutor). Each bounded wait releases the executor between polls so shutdown and cancellation can proceed.
- [CLibtorrent](Sources/CLibtorrent) contains the C++ boundary. It copies [borrowed alerts](https://www.libtorrent.org/reference-Session.html) before another drain. Returned Core Foundation data is retained for Swift. C++ exceptions stay inside the bridge.
- [ProbeSupport](Sources/ProbeSupport) shares the generated fixture between tests and the sandbox host. The separate checkpoint probe accepts the synthetic single-file layout only. Restore validates the identity and piece count and imports only the completed-piece bitmap. Existing user resume files need a separate compatibility importer.
- [Engineering standards](AGENTS.md) and the [implementation plan](IMPLEMENTATION_PLAN.md) track development and verification.
