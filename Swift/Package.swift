// swift-tools-version: 6.2

import Foundation
import PackageDescription

let safetySettings: [SwiftSetting] = [
  .strictMemorySafety(),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

#if arch(arm64)
  let architecture = "arm64"
#elseif arch(x86_64)
  let architecture = "x86_64"
#else
  #error("Unsupported macOS build host")
#endif

// Build the engine first with Scripts/build-libtorrent.sh. Use explicit
// archives so the linker cannot select a system installation by accident.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let dependencies = "\(root)/.build/dependencies/\(architecture)"
let variant = ProcessInfo.processInfo.environment["QBT_SANITIZER"] ?? "release"
guard ["release", "address", "thread"].contains(variant) else {
  fatalError("Use release, address or thread for QBT_SANITIZER")
}
let engine = "\(dependencies)/\(variant)"
let archives = [
  "\(engine)/libtorrent/libtorrent-rasterbar.a",
  "\(dependencies)/openssl/lib/libssl.a",
  "\(dependencies)/openssl/lib/libcrypto.a",
]

let package = Package(
  name: "TorrentCore",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "TorrentCore", targets: ["TorrentCore"]),
    .library(name: "TorrentEngine", targets: ["TorrentEngine"]),
    .executable(name: "verify-migration", targets: ["VerifyMigration"]),
  ],
  targets: [
    .target(name: "TorrentCore", swiftSettings: safetySettings),
    .target(
      name: "CLibtorrent",
      cxxSettings: [.unsafeFlags(["@\(engine)/bridge.rsp"])],
      linkerSettings: [
        .unsafeFlags(archives.flatMap { ["-Xlinker", $0] }),
        .linkedFramework("SystemConfiguration"),
        .linkedFramework("CoreFoundation"),
      ]
    ),
    .target(
      name: "TorrentEngine", dependencies: ["TorrentCore", "CLibtorrent"],
      swiftSettings: safetySettings),
    .target(
      name: "MigrationSupport", dependencies: ["TorrentCore", "TorrentEngine"],
      swiftSettings: safetySettings),
    .executableTarget(
      name: "VerifyMigration", dependencies: ["MigrationSupport"], swiftSettings: safetySettings),
    .executableTarget(
      name: "SandboxProbe", dependencies: ["ProbeSupport"], swiftSettings: safetySettings),
    .target(
      name: "ProbeSupport", dependencies: ["TorrentEngine", "TorrentCore"],
      swiftSettings: safetySettings),
    .testTarget(
      name: "MigrationSupportTests",
      dependencies: ["MigrationSupport", "TorrentCore", "TorrentEngine", "ProbeSupport"],
      swiftSettings: safetySettings),
    .testTarget(
      name: "TorrentEngineTests", dependencies: ["TorrentCore", "TorrentEngine", "ProbeSupport"],
      swiftSettings: safetySettings),
    .testTarget(
      name: "TorrentCoreTests",
      dependencies: ["TorrentCore"],
      swiftSettings: safetySettings
    ),
  ],
  swiftLanguageModes: [.v6],
  cxxLanguageStandard: .cxx20
)
