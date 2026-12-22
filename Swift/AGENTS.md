# Engineering standards for the native macOS core

Apply these rules throughout `Swift/` alongside the [repository guidelines](../AGENTS.md).
Read the [package guide](README.md) and [current milestone](IMPLEMENTATION_PLAN.md) before changing behavior.
Keep the existing C++ application buildable as a reference. Leave Qt translation files alone.
The repository's human-only policy for community activity applies here too.

## Build for macOS

- Use Swift 6 language mode, complete concurrency checking and [strict memory safety](https://developer.apple.com/documentation/packagedescription/swiftsetting/strictmemorysafety%28_%3A%29) on every Swift target. Use the settings shared in [Package.swift](Package.swift).
- Check the current [Apple developer documentation](https://developer.apple.com/documentation/) and SDK availability before adopting an API. Respect the package deployment target. Explain any change to that target in the plan.
- Prefer the Swift standard library, Foundation and macOS frameworks. Document the concrete benefit, maintenance cost and alternatives before adding a dependency. Keep Qt out of the Swift package.
- Keep libtorrent behind a small C-compatible C++ bridge and a Swift adapter. Keep the application core independent of SwiftUI, AppKit and native handles.

## Work test first

1. **Red.** Express one observable behavior or reproduce a bug with a failing test. Run the focused test and confirm the reason for failure. A broken toolchain or unrelated build failure does not count.
2. **Green.** Make the smallest readable change that satisfies the test. Rerun it.
3. **Refactor.** Simplify names, ownership and control flow. Rerun the affected suite and keep it green. Repeat for the next behavior.

Use [Swift Testing](https://developer.apple.com/documentation/testing) for unit and integration tests. Parameterize cases when the same rule applies to several inputs. Use XCTest for performance measurements and XCUITest for UI flows.

- Give each test its own temporary directory, store and settings. Clean up resources the test owns. Never open a live profile for writing or contact public peers in tests.
- Prefer deterministic inputs, controlled clocks and observable completions to sleeps. Keep tests independent under parallel execution.
- Cover failures, cancellation, restarts and boundary conditions. Use generated fixtures and local peers for engine integration. Keep expensive integration and endurance runs independently selectable.

## Write clear and efficient Swift

- Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/). Name APIs for how they read at the call site. Use small focused types, value semantics, explicit errors and initializer injection.
- Document public API contracts with DocC. Explain invariants, ownership and non-obvious tradeoffs. Avoid speculative abstractions, force unwraps and discarded errors.
- Follow [Apple's concurrency guidance](https://developer.apple.com/videos/play/wwdc2025/268/). Use main actor isolation for UI, actors for shared mutable state and immutable `Sendable` values across isolation boundaries. Prefer structured tasks and explicit cancellation. Review state assumptions after each suspension.
- Keep blocking disk and native work off the main actor and Swift's cooperative pool. Coalesce progress updates while preserving lifecycle and failure events. Measure using Instruments, signposts and [performance tests](https://developer.apple.com/documentation/xcode/writing-and-running-performance-tests) before optimizing.

## Protect user data

- Start with least privilege. Follow [App Sandbox file access guidance](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox). Balance security scope access, handle stale bookmarks and revoked access, and validate destinations before moves or deletion.
- Treat metadata, paths and remote requests as untrusted. Test traversal, symlinks and unavailable volumes. Removing a transfer keeps its files unless deletion is explicitly requested.
- Store secrets in the [Keychain](https://developer.apple.com/documentation/security/using-the-keychain-to-manage-user-secrets). Use privacy-aware OSLog messages. Keep credentials, sensitive paths, magnet links and tracker tokens out of logs and fixtures.
- Catch exceptions in C++. Copy borrowed data before it expires. Document pointer lifetimes and callback shutdown. Justify any `unsafe`, `@unchecked Sendable` or isolation escape with a local safety argument and regression coverage.
- Import from profile copies into a separate store. Exercise recovery and rollback before enabling migration on user data.

## Check and commit

From `Swift/`, run the formatter after meaningful edits and lint periodically using the Xcode toolchain defaults.

```sh
xcrun swift-format format --in-place --recursive Package.swift Sources Tests Sandbox
xcrun swift-format lint --strict --recursive Package.swift Sources Tests Sandbox
./check.sh
```

Run the full check before committing. Review the diff, including formatting. Keep generated, vendored and unrelated files out of changes. Record completed work and verification in the [implementation plan](IMPLEMENTATION_PLAN.md).

Use [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/) for all future commits. Keep each commit focused and green. Use an imperative subject of at most 50 characters, omit the final period and wrap body text at 72 characters. Use `!` or a `BREAKING CHANGE:` footer for breaking changes.

```text
feat(engine): Add session shutdown
test(core): Cover duplicate torrent IDs
fix(storage): Preserve resume data on failure
```
