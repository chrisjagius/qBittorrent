# Native macOS implementation plan

**Current milestone** — Phase 3 persistence and migration passed local verification with generated copies and a private legacy profile copy. Phase 4 covers files and automation.

**Goal** — Build a macOS-only Swift 6 application core and native desktop client. Keep libtorrent 2.1 as the engine. Maintain the existing Qt application as a working reference while the Swift client develops independently.

## How to track progress

Follow the [engineering standards](AGENTS.md). Check an item when its behavior is verified. Record the command, test or measurement under that phase. When all its criteria pass, update the current milestone. Estimates are initial engineering effort for one developer, assuming some work can overlap. Revisit them after the engine and sandbox experiments.

## Architecture decisions

- Start with a single Swift package. See the [current targets](README.md#architecture). Add each new target when its first behavior needs it.
- Keep the dependency direction simple. `TorrentMac` uses `TorrentCore`. The core defines the engine contract. `TorrentEngine` implements it through `CLibtorrent`. The application supplies the engine and persistence dependencies at startup.
- Use main actor isolation and Observation for presentation. A session actor owns mutable torrent state and publishes immutable snapshots. Keep queue and policy calculations independent of the UI and engine.
- Use Apple frameworks first. Evaluate SwiftData for persistent metadata, filesystem storage for engine records and system SQLite for compatibility or measured performance needs. Keep transient transfer rates in memory.
- macOS 14 remains the provisional distribution goal. The static engine and Swift package target macOS 14. Validate on the oldest supported OS before release.
- Keep any HTTP service optional and disabled by default. Local UI operations call the Swift core directly. Decide on process isolation, plugin support and HTTP implementation after testing sandbox constraints.
- Use the existing [session](../src/base/bittorrent/session.h), [torrent](../src/base/bittorrent/torrent.h) and [Web API](../WebAPI_Changelog.md) behavior as compatibility references. Record intentional differences explicitly.

## Phase 0 — Engineering foundation

Initial estimate of 3–5 days.

- [x] Create a macOS-only [Swift package](Package.swift) independent of the CMake build.
- [x] Enable Swift 6 concurrency checks and strict memory safety diagnostics for source and test targets.
- [x] Establish a red–green–refactor cycle with [Swift Testing](Tests/TorrentCoreTests/ProfilePathsTests.swift) using an isolated temporary profile path.
- [x] Provide [local checks](check.sh) and [macOS CI](../.github/workflows/ci_swift.yaml) for default formatting, strict lint, Release compilation and tests.
- [x] Document native architecture, secure engineering practices, test strategy and Conventional Commits.

**Evidence** — `./Swift/check.sh` passed on Apple Silicon with Xcode 27.3 and Swift 6.4.4. Two tests passed, including three invalid root cases. A failing `file:relative` case demonstrated why the initializer checks both the scheme and absolute path. The workflow uses the same command. Hosted execution remains unverified.

## Phase 1 — Engine bridge and sandbox feasibility

Initial estimate of 1–2 weeks. Start with the existing [session integration](../src/base/bittorrent/sessionimpl.cpp) and [native extensions](../src/base/bittorrent/nativesessionextension.cpp).

- [x] Write failing tests for valid and invalid magnets, torrent files and v1, v2 and hybrid identities. Use generated, offline fixtures.
- [x] Pin and document the libtorrent 2.1 build and ABI settings. Create a narrow C-compatible bridge with owned values, explicit errors and deterministic cleanup.
- [x] Test session creation, alert delivery, cancellation and shutdown. Copy borrowed alerts before the next drain. Prevent late callbacks from reaching destroyed state.
- [x] Build a small sandboxed test host. Prove inbound and outbound local peer connections, chosen directory access, bookmark restoration, revoked access and external volume handling.
- [x] Complete a loopback transfer between controlled peers. Pause, save, shut down, restore partial data and finish. Verify output against the fixture.
- [x] Repeat lifecycle tests under Address Sanitizer and Thread Sanitizer separately. Record CPU, memory and throughput baselines against the Qt build using the same fixture.

**Verification** — [Local checks](check.sh) passed the Release build, strict lint and all ten Swift tests on macOS 27.3 with Swift 6.4.4. [Reproduction steps](README.md#run-the-checks) include independent sanitizer runs and the signed sandbox host.

**Identity** — Offline v1, v2 and hybrid fixtures failed against the empty adapter and passed with libtorrent 2.1.3 (ABI 2). The local Homebrew dylib requires macOS 27. Deployment compatibility needs a separate build of the engine before shipping on earlier macOS releases.

**Lifecycle** — Four concurrent session lifecycles and a cancelled read passed. Shutdown also interrupted an active read, and a second simultaneous reader was rejected. The bridge uses bounded alert waits on a serial executor and never registers a Swift callback.

**Transfer** — The loopback integration test checkpointed 32 of 64 pieces, destroyed the receiving engine, restored the same count before reconnecting, then compared all 1,048,576 bytes against the generated original.

**App Sandbox** — An ad hoc signed host transferred in its container and on a disposable HFS+ disk image. A separate test process supplied an implicit grant for an empty directory. The host persisted an app-scoped bookmark and restored it on a new launch. Removing write access produced Cocoa error 513, restoring access allowed the transfer, and ejecting the image produced error 4 without remounting. A second run selected the empty folder through the native open panel, verified the payload, restored the bookmark after relaunch and rejected access after ejection. Both test bookmarks were removed. A disk image exercises mounting and removal but does not cover physical drive behavior.

**Sanitizers** — Separate Address Sanitizer and Thread Sanitizer runs passed the lifecycle and transfer tests. The prebuilt dependency itself is uninstrumented.

**Performance baseline** — Three successful paired Release runs on Apple Silicon, macOS 27.3, using the same [generated 1 MiB torrent](Sources/ProbeSupport/Fixture.swift) and a separate Swift seed. Each fresh receiver downloaded the full payload in one pass. The Qt reference was `80e00eecd` with its offscreen GUI, a temporary macOS `qBittorrent.ini` profile, discovery disabled and a loopback listener. An additional OS network restriction limited both receivers to loopback. The first Qt setup attempt used the wrong profile extension, allowed external network activity and timed out. It is excluded.

| Receiver | CPU seconds | Peak RSS (MiB) | Transfer seconds | Effective MiB/s |
| --- | ---: | ---: | ---: | ---: |
| Swift engine harness | 0.0312 | 14.06 | 0.4761 | 2.10 |
| Qt application | 0.2443 | 98.81 | 1.1699 | 0.85 |

These are medians. CPU and peak resident memory cover the receiver process lifetime via `wait4`. Transfer time runs from requesting the seed connection through matching the output to the original, sampled every 5 ms. The Swift harness has fewer responsibilities than the full application. This short test includes connection overhead and does not predict sustained throughput.

**Exit met locally** — The [restart test](Tests/TorrentEngineTests/TransferTests.swift) passes, including rejection of a corrupt checkpoint. Revisit deployment compatibility, physical volumes and hosted CI before distribution.

## Phase 1.5 — Build the pinned engine from source

- [x] Pin libtorrent 2.1.3 as a Git submodule and verify required nested dependencies.
- [x] Build a static library with Apple Clang and CMake for macOS 14. Resolve Boost and TLS dependencies.
- [x] Link SwiftPM without Homebrew libtorrent or hardcoded installation paths.
- [x] Update CI, sanitizer coverage, developer instructions and bundled notices.
- [x] Check the deployment target, dynamic dependencies, local transfer, restart and signed sandbox probe.

**Deployment** — The new [linkage check](Scripts/check-linkage.sh) rejected the Phase 1 probe, which linked Homebrew libtorrent and declared macOS 27.0. The installed OpenSSL archives also targeted macOS 27. Building both from source lets the package, engine and TLS libraries share the macOS 14 deployment target. The Release probe now links only Apple system libraries and frameworks.

**Build decisions** — [Build instructions](README.md#building-the-dependencies) cover the pinned libtorrent 2.1.3 submodule, its nested `try_signal` dependency and checksum-verified OpenSSL 3.5.10. CMake and Ninja reuse the engine's own build settings and export them to the SwiftPM bridge. The build uses the SDK routing header in place of libtorrent's iPhone fallback. Boost is header-only here (tested with 1.92.0). Using installed headers avoids a second large checkout but leaves the Boost version dependent on the build environment. Static dependencies add initial build time and require monitoring releases and rebuilding for security fixes. Review [bundled notices](ThirdPartyNotices.md) and provide corresponding source and build instructions before distributing binaries.

**Concurrency** — Instrumenting libtorrent exposed a data race in `listen_socket_t::next_id()`. Multiple session threads incremented a shared counter. A [build-time patch](Scripts/atomic-listener-id.patch) uses a relaxed atomic increment on a private copy of the header. Its digest guard requires review on updates. The [lifecycle test](Tests/TorrentEngineTests/LifecycleTests.swift) holds four listeners open concurrently and signals when a read begins instead of polling actor state. Thread Sanitizer runs unrelated tests serially after intermittent reports involving reuse of thread-local `errno` storage. Six consecutive repeat runs passed without suppressions.

**Exit met locally** — On Apple Silicon with macOS 27.3, `./Swift/check.sh` passed strict lint, Release compilation, archive and linkage checks and all ten tests. The `address` and `thread` variants each passed four lifecycle and transfer tests with the engine and Swift package instrumented. OpenSSL remains uninstrumented. The signed sandbox probe restored 32 pieces and verified all 1,048,576 bytes. A clean checkout reproduced the build and signed transfer. Missing submodules, a corrupt source archive and missing license files were rejected. Running on macOS 14, Intel hardware and hosted CI remains unverified.

## Phase 2 — Session and domain logic

Initial estimate of 2–3 weeks.

- [x] Define the Swift engine contract, a deterministic test double and immutable torrent, file, tracker and session models.
- [x] Implement add, duplicate detection, metadata retrieval, start, stop, recheck and removal. Keep content by default.
- [x] Implement queue ordering, tracker management, file selection, priorities and bandwidth limits.
- [x] Test event ordering, cancellation, reentrancy, backpressure and shutdown. Preserve completion and error events under heavy progress traffic.

**Core verification** — The [session policy suite](Tests/TorrentCoreTests/SessionTests.swift) exercises duplicate hybrid aliases, failure atomicity, queue movements, settings and metadata enrichment. A scripted batch of 10,000 progress samples preserves the latest count followed by completion and failure. Pending reads allow commands while rejecting a second reader and terminate on cancellation or shutdown.

**Native verification** — [Headless tests](Tests/TorrentEngineTests/ManagedTests.swift) ran two transfers in one session against separate loopback seeds, rechecked each, removed them and compared every retained byte. A third transfer fetched its metadata from a local peer before downloading. Two-file selection, tracker replacement and destination validation passed. A regression test caught traversal through a symlink in a parent directory. Admission now checks the resolved path and reserves the directory by device and inode.

**Reference comparison** — A local run of the Qt build at `80e00eecd` used four generated private torrents in a fresh temporary macOS profile. Queueing was enabled, discovery disabled and the authenticated Web API bound to loopback. The OS restricted networking to loopback. Numbering items by their initial queue order, the following results are the expectations in `SessionTests.queue`.

| Movement | Selection | Resulting order |
| --- | --- | --- |
| Up | 2, 1 | 1, 2, 0, 3 |
| Down | 2, 1 | 0, 3, 1, 2 |
| Top | 3, 1 | 1, 3, 0, 2 |
| Bottom | 3, 1 | 0, 2, 1, 3 |

Starting without peers produced `stalledDL`. Stopping and requesting a recheck left the item stopped. Removing one with `deleteFiles=false` left three records. The Swift suite checks these lifecycle rules and recorded queue orders without launching Qt. Swift exposes the requested stop setting separately from activity and does not yet distinguish stalled downloads.

**Scope** — [Session usage](README.md#headless-session) describes the loopback restrictions and single event consumer. Discovery endpoints from untrusted inputs are ignored, tracker replacement accepts explicit loopback UDP endpoints, and duplicate adds never merge trackers. Each transfer needs an empty directory under exclusive caller control. Persistence, shared download paths, deletion, public networking and automatic queue scheduling remain outside this milestone.

### Phase 1.5 integration

- [x] Reconcile the pinned engine build and the headless session targets. Keep the [sanitizer scripts](README.md#run-the-checks) that instrument libtorrent.
- [x] Run the full package under both sanitizers. Removing the four-test filter brought all 28 tests into both runs, including the session policy and headless engine suites.
- [x] Reproduce and resolve the intermittent Thread Sanitizer reports during cancellation and shutdown. Keep native waits off Swift's cooperative pool.
- [x] Recheck the full package, static linkage and signed sandbox transfer.

**Concurrency investigation** — The initial full Thread Sanitizer run reported conflicting accesses to the reader flag and pending events. With 100 cancellations and 100 shutdowns the original queue executor produced six reports. The same test passed after changing only how the actor submits jobs. The [session executor](Sources/TorrentCore/SessionExecutor.swift) now submits each [Swift job](https://developer.apple.com/documentation/swift/unownedjob) exactly once to a private serial Dispatch queue. This makes ordering visible across worker threads without suppressions. The comparison isolates the scheduling path but does not establish whether the original reports represented simultaneous execution.

**Regression coverage** — The scripted engine signals its first poll after the reader slot is reserved. Each run verifies that a second reader is rejected, a command succeeds while the read is pending, and cancellation or shutdown interrupts the read. The test repeats each case 100 times using fresh sessions.

**Exit met locally** — After merging `master` at `72ad2c0c2`, `./Swift/check.sh` passed strict lint, Release compilation, deployment and linkage checks and all 28 tests on Apple Silicon with Swift 6.4.4. The `address` and `thread` variants each passed all 28 tests with libtorrent instrumented. OpenSSL remains uninstrumented. The signed [sandbox probe](README.md#sandbox-probe) restored 32 pieces and verified all 1,048,576 bytes.

## Phase 3 — Persistence and migration

Initial estimate of 2–4 weeks.

- [x] Benchmark versioned SwiftData schemas and migration using representative libraries. Record the store decision and recovery strategy.
- [x] Persist settings, torrent records, categories, tags, queue positions and resume data. Exercise periodic saves, interrupted writes and restart.
- [x] Import copies of [legacy profiles](../src/base/bittorrent/bencoderesumedatastorage.cpp) and [SQLite profiles](../src/base/bittorrent/dbresumedatastorage.cpp). Preserve qBittorrent-specific fields and report unsupported settings.
- [x] Test missing files, stale bookmarks, offline volumes and rollback. Keep the original store untouched.

**Store evaluation (2026-12-23)** — The [SwiftData benchmark](Tests/TorrentCoreTests/ProfileBenchmark.swift) adds an optional category to ordered records. With `QBT_PROFILE_COUNT=10000`, migrating, fetching and checking 4 KiB records took 127.8 ms in Release.

A separate local benchmark used the same schemas and five offline libtorrent checkpoints ranging from 876 to 87,573 bytes. Pending magnets accounted for 10% of rows. The remaining rows used 2 pieces (20%), 64 pieces (50%), 512 pieces (15%) or 4,096 pieces (5%). After migration, the benchmark changed categories and resume data on 1% of rows, saved, reopened and verified every field and byte. All six runs passed. The table shows medians from three fresh stores per size. The mix and timings may differ for real libraries.

| Rows | Migrate, fetch and verify | Edit 1% and save |
| ---: | ---: | ---: |
| 1,000 | 12.3 ms | 2.5 ms |
| 10,000 | 158.5 ms | 14.4 ms |

**Store decision and recovery** — [Managed profiles](README.md#managed-profiles) use a versioned binary property list. This keeps queue state, metadata and checkpoints in one atomic replacement. The cost is rewriting the full archive on each save. New archives publish by hard link without overwriting an existing file. Version 1 upgrades in memory, including the SQLite stopped override. Version 2 retains the original imported resume bytes separately from new engine checkpoints. On failure preserve the last archive and retry from the untouched source copy into a new destination.

**Restoration** — The managed session preflights grants, full identities and duplicate ownership. It admits the queue paused, applies priorities and limits, then starts only active transfers. It retains selections for pending magnets. A native admission failure closes the new session and clears partial state. Existing payloads are rehashed. The offline tests measured 0, 16,384 and 32,768 verified bytes after removing, truncating or retaining the same two-piece fixture.

**Migration evidence** — [Field comparisons](Tests/TorrentCoreTests/MigrationTests.swift) cover both backends, earlier SQLite defaults, queue ordering, v2-only records, exact metadata, raw extensions and normalized qBittorrent fields. Pending SQLite WAL and rollback journal files block publication and remain unchanged. [Configuration tests](Tests/TorrentCoreTests/ProfileConfigurationTests.swift) cover Qt settings, unused categories and tags, pending files and unsupported values. [Restart tests](Tests/TorrentEngineTests/ProfileRestartTests.swift) include a transfer with the info dictionary stored separately as in Qt. They interrupt publication after staging, reject an unavailable destination, retry, edit queue order and limits, reopen and verify the payload. Both generated source copies remain byte-identical.

**Recovery** — A temporary signed test host saved an app-scoped bookmark through `TorrentSession.add` and restored the managed archive on a new launch. Ejecting a disposable HFS+ image left it offline during restore. Remounting allowed recovery. Renaming the folder made the bookmark stale. Both failed restores left the queue empty and the archive byte-identical. Explicit reselection restored the transfer and the next save cleared the stale grant. These checks passed under both `/Volumes` and `/private/tmp` after a [directory validation fix](Sources/TorrentEngine/ManagedEngine.swift). The [regression test](Tests/TorrentEngineTests/ManagedRestoreTests.swift) covers the latter spelling. The signed [sandbox probe](README.md#sandbox-probe) also refused writes after permission removal, recovered when write access returned, restored 32 pieces and verified all 1,048,576 bytes.

**Verification** — On Apple Silicon with macOS 27.3.1 and Swift 6.4.4, `./Swift/check.sh`, its `address` and `thread` variants and `xcrun swift test -c release` passed all 63 Swift Testing tests and the optional XCTest benchmark. The runs used `QBT_PROFILE_COUNT=10000` for Debug and Release and `1000` for each sanitizer. All six previously blocked loopback tests passed. Two additional runs of the Thread Sanitizer build passed. Strict lint, Release compilation, deployment target, linkage, bundled notices and ad hoc signing checks passed. OpenSSL remains uninstrumented.

**Hosted verification** — The [Swift checks](https://github.com/chrisjagius/qBittorrent/actions/runs/51543191005) and [macOS builds and tests](https://github.com/chrisjagius/qBittorrent/actions/runs/51543191058) passed for `db3354427`. These runs predate the offline verifier.

**Offline verifier** — [verify-migration](README.md#verify-a-profile-copy-offline) checks rollback, retry, checkpoint and restart against an explicit copy. The Release executable passed on disposable legacy and SQLite profiles with 1,000 records each, including 500 stopped transfers and 100 pending magnets. All 1,904 source files remained byte-identical. The verifier checks recorded progress without opening downloaded files. Locally, all 78 Swift Testing tests and the benchmark passed in Debug, Release, Address Sanitizer and Thread Sanitizer builds. The signed sandbox probe also passed.

**File preferences and reporting** — The [importer](Sources/TorrentCore/ProfileConfiguration.swift) validates and archives the remember-destination flag, deletion mode for source torrent files and default selection for removing downloaded content. Both deletion choices require fresh confirmation before future use. The [verifier](README.md#verify-a-profile-copy-offline) compares archived preferences with both sessions and the reopened checkpoint. It reports deferred, intentionally excluded, obsolete Qt and unknown settings separately from torrent extensions. [Regression tests](Tests/MigrationSupportTests/MigrationVerifierTests.swift) cover both formats, report privacy and a SQLite column sharing a name with a preference.

**Local follow-up** — A private read-only legacy copy passed rollback, import, checkpoint and offline restart. All eight expected settings matched the copied configuration and survived restart. Every skipped key was classified and the copy remained unchanged. No profile data was added to the repository. All 81 Swift Testing tests and the optional benchmark passed in Debug, Release and both sanitizer builds. The signed sandbox probe passed.

**Review fixes** — A [pending magnet](Tests/TorrentCoreTests/SessionPersistenceTests.swift) preserves a partial selection across restart, including files omitted from the selection. The importer and native engine accept [unchanged paths](Tests/TorrentEngineTests/MappedRestoreTests.swift) at the original file indices. Legacy scans ignore unrelated filenames. [Hybrid recovery tests](Tests/MigrationSupportTests/HybridImportTests.swift) exercise both storage formats and queue orders, metadata fallback, pending magnets and conflicting identities. The verifier checks the surviving resume bytes and queue order after consolidation.

**Review verification** — All 94 Swift Testing tests and the XCTest benchmark passed locally in Debug, Release, Address Sanitizer and Thread Sanitizer builds. Strict lint and the signed sandbox probe passed. The Release verifier passed on 1,000-record legacy and SQLite fixtures and on the private read-only legacy copy, both with and without the copied settings. All source files remained unchanged.

**Exit met locally** — Copied legacy and SQLite profiles resumed after restart. The tests verified field-level equivalence and unchanged sources after successful and interrupted imports. Follow up with a real-world SQLite copy and physical removable drives. Credentials and unrecognized global settings are excluded. Embedded private keys abort import. Imported configuration and share rules remain inactive. Renamed or unverifiable paths still require Phase 4 handling.

## Phase 4 — Files and automation

Initial estimate of 2–4 weeks.

- [ ] Implement category paths, incomplete filenames, moves, renames and safe removal. Compare [custom storage behavior](../src/base/bittorrent/customstorage.cpp).
- [ ] Add watched directories with FSEvents, automatic management, disk space checks, share limits and bandwidth schedules.
- [ ] Test traversal, symlinks, conflicting paths, full disks, disconnections and cancellation during moves.

**Exit** — Local and removable-volume fixtures survive interrupted operations without unintended overwrites or deletion.

## Phase 5 — Networking and macOS services

Initial estimate of 2–3 weeks.

- [ ] Add URLSession downloads and Network.framework path monitoring. Verify proxy, interface binding, IP filtering, IPv4 and IPv6 behavior with libtorrent.
- [ ] Integrate Keychain, privacy-aware logging, notifications, power activity management and sleep or wake handling.
- [ ] Evaluate GeoIP updates, launch at login and external automation under least privilege.

**Exit** — The app recovers from network and sleep transitions, respects selected interface restrictions and keeps credentials out of logs.

## Phase 6 — Native desktop MVP

Initial estimate of 4–6 weeks. UI work can start after the Phase 2 contracts stabilize.

- [ ] Build a SwiftUI shell with Observation, menus, sidebar, transfer table, inspector, settings and accessible keyboard navigation.
- [ ] Support opening torrent documents and magnets, drag and drop, file selection, pause, resume, progress and removal confirmation.
- [ ] Integrate Finder, Dock and menu bar actions. Compare SwiftUI Table and AppKit performance with 10,000 records using Instruments.

**Exit** — An XCUITest flow covers adding and controlling a transfer, restarting the client and removing the transfer while keeping its files.

## Phase 7 — RSS, search and plugins

Initial estimate of 4–8 weeks.

- [ ] Implement RSS and Atom parsing, subscriptions, download rules, scheduling and duplicate prevention.
- [ ] Evaluate compatibility with the [Python search engine](../src/searchengine/README.md) and [Lua examples](../examples/plugins) under sandbox restrictions.
- [ ] Document permission boundaries and decisions about subprocesses or XPC. Test cancellation, timeouts and plugin failure isolation.

**Exit** — Supported automation scenarios pass with local fixtures. Document any incompatible features and migration options.

## Phase 8 — Optional Web API

Initial estimate of 4–8 weeks.

- [ ] Select a maintained HTTP implementation. Verify authentication, origin checks, request limits, TLS and explicit network exposure settings.
- [ ] Target Web API 2.17.0 compatibility for application settings, transfers, torrents, synchronization, logs, RSS and search.
- [ ] Run contract tests against both clients and assess reuse of the existing WebUI.

**Exit** — Recorded client workflows pass against the Swift service. The service stays off by default and unsupported endpoints are documented.

## Phase 9 — Hardening and distribution

Initial estimate of 4–8 weeks or more.

- [ ] Measure throughput, idle CPU, memory, launch, energy use and responsiveness against Phase 1 baselines. Establish regression budgets from repeatable results.
- [ ] Exercise large libraries, long transfers, forced termination, profile recovery, upgrades, rollback and a 72-hour endurance run.
- [ ] Bundle required libraries and license notices, sign with Hardened Runtime, notarize and validate installation and updates on clean Macs.

**Exit** — A signed build works on the supported macOS range without Homebrew. Record performance, recovery, compatibility and distribution results.
