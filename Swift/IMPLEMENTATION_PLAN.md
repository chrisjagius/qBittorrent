# Native macOS implementation plan

**Current milestone** — Phase 0 is complete locally. Phase 1 is next. The first hosted Swift CI run is pending.

**Goal** — Build a macOS-only Swift 6 application core and native desktop client. Keep libtorrent 2.1 as the engine. Maintain the existing Qt application as a working reference while the Swift client develops independently.

## How to track progress

Follow the [engineering standards](AGENTS.md). Check an item when its behavior is verified. Record the command, test or measurement under that phase. When all its criteria pass, update the current milestone. Estimates are initial engineering effort for one developer, assuming some work can overlap. Revisit them after the engine and sandbox experiments.

## Architecture decisions

- Start with a single Swift package. Today only `TorrentCore` and its tests exist. Add each new target when its first behavior needs it.
- Keep the dependency direction simple. `TorrentMac` uses `TorrentCore`. The core defines the engine contract. `TorrentEngine` implements it through `CLibtorrent`. The application supplies the engine and persistence dependencies at startup.
- Use main actor isolation and Observation for presentation. A session actor owns mutable torrent state and publishes immutable snapshots. Keep queue and policy calculations independent of the UI and engine.
- Use Apple frameworks first. Evaluate SwiftData for persistent metadata, filesystem storage for engine records and system SQLite for compatibility or measured performance needs. Keep transient transfer rates in memory.
- Start with macOS 14 for SwiftData and Observation availability. This is a provisional deployment floor. Validate on the oldest supported OS before release.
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

- [ ] Write failing tests for valid and invalid magnets, torrent files and v1, v2 and hybrid identities. Use generated, offline fixtures.
- [ ] Pin and document the libtorrent 2.1 build and ABI settings. Create a narrow C-compatible bridge with owned values, explicit errors and deterministic cleanup.
- [ ] Test session creation, alert delivery, cancellation and shutdown. Copy borrowed alerts before the next drain. Prevent late callbacks from reaching destroyed state.
- [ ] Build a small sandboxed test host. Prove inbound and outbound local peer connections, chosen directory access, bookmark restoration, revoked access and external volume handling.
- [ ] Complete a loopback transfer between controlled peers. Pause, save, shut down, restore partial data and finish. Verify output against the fixture.
- [ ] Repeat lifecycle tests under Address Sanitizer and Thread Sanitizer separately. Record CPU, memory and throughput baselines against the Qt build using the same fixture.

**Exit** — A reproducible Swift integration test completes a local transfer across restart. Record the sandbox capabilities and any unresolved constraints before expanding the engine.

## Phase 2 — Session and domain logic

Initial estimate of 2–3 weeks.

- [ ] Define the Swift engine contract, a deterministic test double and immutable torrent, file, tracker and session models.
- [ ] Implement add, duplicate detection, metadata retrieval, start, stop, recheck and removal. Keep content by default.
- [ ] Implement queue ordering, tracker management, file selection, priorities and bandwidth limits.
- [ ] Test event ordering, cancellation, reentrancy, backpressure and shutdown. Preserve completion and error events under heavy progress traffic.

**Exit** — Multiple torrents run without Qt or a GUI. A repeatable test suite compares lifecycle and queue behavior with the reference client.

## Phase 3 — Persistence and migration

Initial estimate of 2–4 weeks.

- [ ] Benchmark versioned SwiftData schemas and migration using representative libraries. Record the store decision and recovery strategy.
- [ ] Persist settings, torrent records, categories, tags, queue positions and resume data. Exercise periodic saves, interrupted writes and restart.
- [ ] Import copies of [legacy profiles](../src/base/bittorrent/bencoderesumedatastorage.cpp) and [SQLite profiles](../src/base/bittorrent/dbresumedatastorage.cpp). Preserve qBittorrent-specific fields and report unsupported settings.
- [ ] Test missing files, stale bookmarks, offline volumes and rollback. Keep the original store untouched.

**Exit** — A copied profile resumes correctly after restart. Verify field-level equivalence and unchanged source files after successful and interrupted imports.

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
