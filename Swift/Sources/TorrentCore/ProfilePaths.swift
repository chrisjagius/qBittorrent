import Foundation

#if !os(macOS)
  #error("TorrentCore requires macOS.")
#endif

/// Locations for a single profile. Resolving the paths performs no file operations.
public struct ProfilePaths: Sendable {
  /// The directory for original torrent metadata.
  public let torrents: URL

  /// The directory for libtorrent resume records.
  public let resumeData: URL

  /// Returns nil unless the caller supplies an absolute file URL.
  public init?(root: URL) {
    guard root.isFileURL, root.path().hasPrefix("/") else { return nil }

    torrents = root.appending(component: "Torrents", directoryHint: .isDirectory)
    resumeData = root.appending(component: "ResumeData", directoryHint: .isDirectory)
  }
}
