// swift-tools-version: 6.2

import PackageDescription

let safetySettings: [SwiftSetting] = [
  .strictMemorySafety(),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
  name: "TorrentCore",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "TorrentCore", targets: ["TorrentCore"])
  ],
  targets: [
    .target(name: "TorrentCore", swiftSettings: safetySettings),
    .testTarget(
      name: "TorrentCoreTests",
      dependencies: ["TorrentCore"],
      swiftSettings: safetySettings
    ),
  ],
  swiftLanguageModes: [.v6]
)
