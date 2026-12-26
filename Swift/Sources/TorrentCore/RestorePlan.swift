import Foundation

extension InfoHashes {
  /// The Qt client prefers the first 20 bytes of v2, with v1 as a hybrid alias.
  /// Full identities, never these storage keys, reserve session ownership.
  package var profileKeys: [String] {
    [v2, v1].compactMap { hash in
      hash?.prefix(20).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
  }
}

extension ResumePolicy {
  init(_ torrent: TorrentSnapshot) {
    self.init(
      stopped: torrent.isStopped, downloadLimit: torrent.downloadLimit,
      uploadLimit: torrent.uploadLimit,
      priorities: Dictionary(uniqueKeysWithValues: torrent.files.map { ($0.index, $0.priority) }))
    trackers = torrent.trackers.map(\.url)
  }
}

/// An inert description. Only explicit grants supply directories. Never
/// connect to imported trackers or peer hints from the native resume data.
struct RestorePlan {
  let record: LibraryProfile.Record
  let source: TorrentSource
  let hashes: InfoHashes
  let directory: URL
  let grant: DirectoryGrant?
  let policy: ResumePolicy
  let trackers: [Tracker]

  init(
    record: LibraryProfile.Record, directory: URL?, useSavedBookmarks: Bool,
    engine: any RestoringEngine
  ) throws {
    self.record = record
    if let directory {
      self.directory = directory
      grant = nil
    } else if useSavedBookmarks, let bookmark = record.bookmark {
      let access = try DirectoryGrant(bookmark: bookmark)
      self.directory = access.directory
      grant = access
    } else {
      throw SessionError.invalidInput
    }
    source = try record.metadata.map(TorrentSource.metadata) ?? engine.source(from: record.resume)
    hashes = try engine.identify(source)
    guard hashes.profileKeys.contains(record.id.lowercased()) else {
      throw SessionError.invalidInput
    }
    if let saved = record.policy {
      policy = saved
    } else {
      var imported = try engine.policy(from: record.resume)
      if let stopped = record.imported?.stopped { imported.stopped = stopped }
      policy = imported
    }
    trackers = policy.trackers.compactMap { Tracker(url: $0) }
    guard policy.downloadLimit >= 0, policy.uploadLimit >= 0,
      trackers.count == policy.trackers.count, Set(trackers).count == trackers.count
    else { throw SessionError.invalidInput }
  }
}

/// Own one security scope until the engine has stopped using the folder.
/// A failed admission releases it automatically. Never prompt or mount a volume.
final class DirectoryGrant {
  let directory: URL
  let bookmark: Data

  init(bookmark: Data) throws {
    self.bookmark = bookmark
    var stale = false
    directory = try URL(
      resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
      relativeTo: nil, bookmarkDataIsStale: &stale)
    guard !stale, directory.startAccessingSecurityScopedResource() else {
      throw SessionError.invalidInput
    }
  }

  deinit { directory.stopAccessingSecurityScopedResource() }
}
