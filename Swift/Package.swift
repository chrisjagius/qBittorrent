// swift-tools-version: 6.2

import Foundation
import PackageDescription

let safetySettings: [SwiftSetting] = [
  .strictMemorySafety(),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

#if arch(arm64)
  let homebrew = "/opt/homebrew"
#else
  let homebrew = "/usr/local"
#endif

// Mirror the shared library's public compile definitions from libtorrent-rasterbar.pc.
let engineSettings: [CXXSetting] =
  [
    .unsafeFlags(["-isystem", "\(homebrew)/include"]),
    .define("TORRENT_ABI_VERSION", to: "2"),
  ]
  + [
    "TORRENT_LINKING_SHARED", "BOOST_ASIO_NO_DEPRECATED", "BOOST_SYSTEM_USE_UTF8",
    "TORRENT_USE_OPENSSL", "TORRENT_USE_LIBCRYPTO", "TORRENT_SSL_PEERS",
    "OPENSSL_NO_SSL2", "OPENSSL_NO_SSL3", "OPENSSL_NO_TLS1", "OPENSSL_NO_TLS1_1",
    "OPENSSL_NO_DTLS1",
  ].map { CXXSetting.define($0) }

// The Homebrew bottle targets its host macOS major. Release builds will need
// a compatible libtorrent build before we can target older systems.
let hostMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

let package = Package(
  name: "TorrentCore",
  platforms: [.macOS("\(max(14, hostMajor)).0")],
  products: [
    .library(name: "TorrentCore", targets: ["TorrentCore"]),
    .library(name: "TorrentEngine", targets: ["TorrentEngine"]),
  ],
  targets: [
    .target(name: "TorrentCore", swiftSettings: safetySettings),
    .target(
      name: "CLibtorrent",
      cxxSettings: engineSettings,
      linkerSettings: [
        .unsafeFlags(["-L\(homebrew)/lib"]),
        .linkedLibrary("torrent-rasterbar"),
        .linkedFramework("CoreFoundation"),
      ]
    ),
    .target(
      name: "TorrentEngine", dependencies: ["TorrentCore", "CLibtorrent"],
      swiftSettings: safetySettings),
    .executableTarget(
      name: "SandboxProbe", dependencies: ["ProbeSupport"], swiftSettings: safetySettings),
    .target(name: "ProbeSupport", dependencies: ["TorrentEngine"], swiftSettings: safetySettings),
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
