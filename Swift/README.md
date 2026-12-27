# Native macOS torrent core

The Swift 6 package builds independently of the [Qt client](../README.md).
The headless session manages multiple torrents and retrieves magnet metadata through libtorrent. It runs entirely on loopback. Profile persistence is experimental. Wider networking and the native desktop UI are later milestones.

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
xcrun swift test --filter SessionTests
xcrun swift test --filter ManagedTests
xcrun swift test --filter IdentityTests
xcrun swift test --filter TransferTests
xcrun swift-format format --in-place --recursive Package.swift Sources Tests Sandbox
./check.sh
```

The [transfer test](Tests/TorrentEngineTests/TransferTests.swift) generates a private 1 MiB fixture in a new temporary directory. The receiving session requests half the pieces, pauses, flushes a checkpoint and shuts down. A fresh native session restores the completed pieces before connecting, then the test compares every output byte. Discovery is disabled. Only explicit TCP connections to 127.0.0.1 are allowed. Tests require neither public peers nor a real torrent profile.

From `Swift/`, run the sanitizers separately. Each runs the full test suite against an instrumented libtorrent and Swift package in its own directory. OpenSSL stays uninstrumented. Thread Sanitizer runs separate tests serially to avoid interference from reused thread-local storage. The [lifecycle test](Tests/TorrentEngineTests/LifecycleTests.swift) starts four sessions concurrently. The [session tests](Tests/TorrentCoreTests/SessionTests.swift) repeat cancellation and shutdown while a read is pending.

```sh
./check.sh address
./check.sh thread
```

## Managed profiles

[ProfileStore](Sources/TorrentCore/ProfileStore.swift) owns one archive in an existing private, local directory. Keep a single writer and use a filesystem that supports hard links. Archives can contain sensitive metadata, resume records and security-scoped bookmarks. Keep them private.

### Import a copy

Close the Qt client and supply a separate copy of either the `BT_backup` folder or a standalone SQLite database. A pending WAL or rollback journal causes the import to fail. Supply a copied configuration directory separately for `qBittorrent.ini` or `qBittorrent.conf`, global tags and `categories.json`. The importer also understands pending `_new` settings and older Qt category maps. Use a new archive URL outside the source and download trees.

```swift
let store = ProfileStore(archiveURL)
let unsupported = try await store.importCopy(.legacy(backupCopy), configuration: configCopy)
// For SQLite, use .sqlite(databaseCopy) instead of .legacy(backupCopy).
let keys = try await store.recordIDs()
```

Review the returned field names before restoring. The [importer](Sources/TorrentCore/ProfileImport.swift) retains original resume bytes, categories, tags, queue order, torrent metadata and qBittorrent fields. Credential-bearing and unrecognized global preferences are excluded. An embedded TLS private key aborts import. Imported paths, tracker lists, limits on sharing, automatic management rules and global preferences never enable access, discovery or automatic actions.

Legacy imports recognize only 40 hexadecimal digits followed by `.fastresume`. Unrelated files and macOS sidecars are ignored. If an interrupted Qt update left both storage keys for a hybrid torrent, the [import queue](Sources/TorrentCore/ImportQueue.swift) keeps its first position and the v2 record. It recovers matching metadata from the v1 record when necessary. Conflicting identities stop the import.

A file mapping is accepted only when the path matches the original metadata byte for byte at the same native file index. Renames and unverifiable mappings block restoration. When a saved selection is nonempty, files omitted from it stay ignored even if the magnet receives its metadata after a restart. An empty selection keeps the default priorities.

The [configuration importer](Sources/TorrentCore/ProfileConfiguration.swift) archives three file preferences. Invalid values stop import before publication. The remembered destination preference grants no filesystem access. Both deletion preferences remain inactive and require fresh confirmation before any future use.

| Qt preference | Accepted values | Meaning |
| --- | --- | --- |
| `AddNewTorrentDialog/RememberLastSavePath` | `true`, `false` | Remember the last destination. Path history stays private. |
| `Core/AutoDeleteAddedTorrentFile` | `Never`, `IfAdded`, `Always` | When to delete a source `.torrent` file. |
| `Preferences/General/DeleteTorrentsFilesAsDefault` | `true`, `false` | Whether the removal dialog initially selects deletion of downloaded content. |

### Restore and checkpoint

For each key, select an exclusive download directory. Existing regular files must match the torrent layout. Unrelated files, overlapping directories, symbolic links and multiply linked files are rejected. Keep the tree under exclusive control until shutdown. Libtorrent rechecks existing bytes and treats missing pieces as incomplete.

```swift
let session = TorrentSession.loopback()
try await store.restore(into: session, directories: approvedDirectories)
// Drive nextEvent() and issue commands as described below.
try await store.save(session)
await session.shutdown()
```

Use a fresh session for restore and discard it on failure. Only the session that created or successfully restored the archive through this store can replace it. New libraries start with `save(_:)`. For periodic saves run `autosave(_:every:)` in a caller-owned task, then cancel and await it before the final save. Handle save failures before shutting down. A new checkpoint retains the original imported resume bytes alongside the current engine record.

A new transfer can use `add(_:bookmark:stopped:)` with an app-scoped bookmark. To reuse these grants on the next launch, explicitly set `useSavedBookmarks: true` for your own trusted archive. Resolution never presents UI or mounts a volume. Supply a replacement directory to override a stale or revoked grant. The next save clears the superseded bookmark.

Import stages an entire archive and publishes it only if the destination is absent. Later saves use atomic replacement. On an unknown version or a failed decode, preserve the existing file and import the original copy into a fresh location. Archive version 1 upgrades in memory on read. The next explicit save writes version 2.

### Verify a profile copy offline

Quit qBittorrent before copying anything. Keep the copy in a private directory outside the repository. Use ordinary files, with no symbolic or hard links. Do not pass the live profile or a download directory. The verifier uses only the paths you supply and cannot tell whether a folder is a copy.

1. Copy the entire `BT_backup` folder, including `queue` if present, or copy the standalone `torrents.db` file. If SQLite still has a WAL or rollback journal, obtain a consistent backup before proceeding. Do not delete sidecars to force an import.
2. Optionally copy `qBittorrent.ini` or `qBittorrent.conf`, any corresponding `_new` file and `categories.json` into a separate `config` folder. Omit `--config` to check only the transfer records.
3. Build once from `Swift/` using the [dependency instructions](#building-the-dependencies). The verification itself runs offline.

```sh
./Scripts/build-libtorrent.sh
xcrun swift build -c release --product verify-migration
verify=.build/release/verify-migration
copy="$HOME/qbt-profile-copy"
```

Choose the command for the copied storage format, adjusting `copy` to the location of your backup.

```sh
"$verify" --legacy "$copy/BT_backup" --config "$copy/config"
```

```sh
"$verify" --sqlite "$copy/torrents.db" --config "$copy/config"
```

The [verifier](Sources/MigrationSupport/MigrationVerifier.swift) interrupts publication of a staged import, checks rollback, retries, saves an offline session and restores it in a fresh engine. It compares source file digests before and after the interruption and at the end. It checks record IDs, recorded queue positions, original resume and metadata bytes, categories, tags, stopped state, limits, priorities and preservation of imported settings. The verifier uses empty temporary download folders and ignores imported paths and bookmarks. It removes its private workspace on normal completion or handled failure.

The verifier compares every archived setting with both restored sessions and the reopened checkpoint. It reports counts without names, paths, hashes, raw field names or values. **Recorded complete pieces** counts the presence flags in the original resume records. Verifying the actual payload would require a separate recheck of downloaded files.

**Unsupported fields** adds the distinct skipped configuration keys and distinct unrecognized torrent fields. The same name in both sources counts once per source. Unrecognized torrent extensions are retained as raw fields. When settings are skipped, the [report](Sources/MigrationSupport/SkippedSettings.swift) separates them into four groups.

| Group | Meaning |
| --- | --- |
| Deferred | Features planned for Phase 5 (services and networking), Phase 6 (desktop) or Phase 7 (RSS). Keep the copy for later migration. |
| Intentionally excluded | Known sensitive settings, commands, path histories, acceptance flags and Qt migration bookkeeping. |
| Obsolete Qt state | Window geometry, widget layout and other Qt presentation state. |
| Unknown settings | Unclassified preferences or category options. Review these before relying on the migration. |

| Exit code | Meaning |
| --- | --- |
| 0 | The supported records passed or help was requested. Review the unsupported field count before relying on the migration. |
| 1 | Verification failed. Examples include missing or malformed inputs, pending transactions, unsupported file mappings, changed source files or a failed restart. |
| 2 | Invalid arguments. Run `"$verify" --help` for usage. |

### Run the generated migration tests

The [restart tests](Tests/TorrentEngineTests/ProfileRestartTests.swift) import generated copies into the real engine with listeners and peers disabled. They interrupt publication, simulate a missing directory, restore two transfers, change queue order and limits, save again and verify a completed payload. The [native tests](Tests/TorrentEngineTests/ManagedRestoreTests.swift) also cover partial data, magnets, hybrid hashes and unsafe destinations.

```sh
xcrun swift test --filter 'Profile|Migration|ResumeInspectionTests|SessionPersistenceTests|ManagedRestoreTests|BookmarkTests'
QBT_PROFILE_COUNT=10000 xcrun swift test --filter ProfileBenchmark
```

## Headless session

Import `TorrentCore` and `TorrentEngine` and create a `TorrentSession.loopback()`. The [integration tests](Tests/TorrentEngineTests/ManagedTests.swift) show the complete lifecycle with local peers.

1. Give each transfer its own empty, private directory. Keep exclusive access until the transfer is removed or the session shuts down. The adapter checks directory identity and rejects symlinks, traversal and occupied paths at admission. It cannot prevent another process from replacing files after admission.
2. Call `add(_:to:stopped:)` with torrent bytes or a magnet. Either full hash of a hybrid reserves the same session-local ID. Duplicate adds fail without merging trackers. A stopped torrent retains its queue slot.
3. Use one consumer to call `nextEvent()` continuously. Each call applies the next accepted engine event. Read `snapshot` for queue-ordered transfers followed by finished items. Progress is sampled and coalesced. A session-wide failure, including native alert overflow, is reported explicitly. Cancel the consumer to interrupt a read.
4. Use `perform(_:on:)` for lifecycle commands, explicit peer connections, tracker replacement, file priorities and per-torrent rate limits. Use the file's reported index because padding files are hidden. Use `move(_:_:)` for queue changes. A magnet waits for metadata validation before requesting pieces.
5. Removal keeps content. Call `shutdown()` to end the session and join native threads. Save through a profile store first if you want to restore the session later.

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
- [TorrentEngine](Sources/TorrentEngine) implements the contract through a [Swift adapter](Sources/TorrentEngine/ManagedEngine.swift) owned by the session. Each [session executor](Sources/TorrentCore/SessionExecutor.swift) runs actor jobs on its own serial Dispatch queue. The session yields between bounded polls so shutdown and cancellation can proceed.
- [CLibtorrent](Sources/CLibtorrent) contains the C++ boundary. It copies [borrowed alerts](https://www.libtorrent.org/reference-Session.html) before another drain. Returned Core Foundation data is retained for Swift. C++ exceptions stay inside the bridge.
- [ProbeSupport](Sources/ProbeSupport) shares the generated fixture between tests and the sandbox host. The separate checkpoint probe accepts the synthetic single-file layout only. Restore validates the identity and piece count and imports only the completed-piece bitmap. The managed restore path independently hashes files and never trusts that bitmap.
- [verify-migration](Sources/VerifyMigration) calls [MigrationSupport](Sources/MigrationSupport) to compare an explicit profile copy with its imported and restarted state. The command has no profile discovery or persistent output.
- [Engineering standards](AGENTS.md) and the [implementation plan](IMPLEMENTATION_PLAN.md) track development and verification.
