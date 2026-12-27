import Foundation
import TorrentCore
import TorrentEngine

/// Only include fixed descriptions, counts and queue positions in diagnostics.
struct VerificationFailure: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

actor MigrationVerifier {
  // Keep source reads and native inspections on a dedicated queue for the actor's lifetime.
  private let queue = DispatchSerialQueue(label: "TorrentMigration.verify")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }

  private let files = FileManager.default
  private enum Injection: Error { case interrupted }

  func verify(_ input: ProfileInput) async throws -> String {
    let before = try input.snapshot()
    let parent = URL.temporaryDirectory.resolvingSymlinksInPath()
    // A custom TMPDIR must not place our archive or downloads inside the supplied copy.
    var sources = [input.configuration].compactMap { $0 }
    if case .legacy(let folder) = input.source { sources.append(folder) }
    for source in sources {
      guard !parent.pathComponents.starts(with: source.resolvingSymlinksInPath().pathComponents)
      else { throw VerificationFailure("Choose a temporary directory outside the supplied copy.") }
    }

    let root = parent.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let result: Result<String, any Error>
    do {
      result = .success(try await exercise(input, before: before, root: root))
    } catch {
      result = .failure(error)
    }
    do {
      try files.removeItem(at: root)
    } catch {
      throw VerificationFailure("Could not remove the private temporary verification directory.")
    }
    try checkUnchanged(input, before)
    return try result.get()
  }

  private func checkUnchanged(_ input: ProfileInput, _ before: InputSnapshot) throws {
    guard (try? input.snapshot()) == before else {
      throw VerificationFailure(
        "The source changed or became unreadable. Retry with a closed copy.")
    }
  }

  private func exercise(_ input: ProfileInput, before: InputSnapshot, root: URL) async throws
    -> String
  {
    let archive = root.appending(component: "profile.plist")
    let interrupted = ProfileStore(archive) { staged, _ in
      let attributes = try FileManager.default.attributesOfItem(
        atPath: staged.path(percentEncoded: false))
      guard let size = attributes[.size] as? NSNumber, size.intValue > 0 else {
        throw VerificationFailure("The staged archive was empty.")
      }
      throw Injection.interrupted
    }
    do {
      _ = try await interrupted.importCopy(input.source, configuration: input.configuration)
      throw VerificationFailure("Interrupted import unexpectedly published an archive.")
    } catch Injection.interrupted {}
    guard try files.contentsOfDirectory(atPath: root.path(percentEncoded: false)).isEmpty else {
      throw VerificationFailure("Interrupted import left a partial archive.")
    }
    try checkUnchanged(input, before)

    let store = ProfileStore(archive)
    let report = try await store.importCopyWithReport(
      input.source, configuration: input.configuration)
    let imported = try await store.load()
    guard before.matches(imported) else {
      throw VerificationFailure(
        "Imported identities, queue, Qt fields, metadata or resume data differ from the copy.")
    }
    let mapped = imported.queue.count { $0.imported?.requiresPathMapping == true }
    guard mapped == 0 else {
      throw VerificationFailure(
        "Cannot restore the whole queue. Records requiring path mapping  \(mapped)")
    }
    var directories: [String: URL] = [:]
    for (index, record) in imported.queue.enumerated() {
      try Task.checkCancellation()
      let directory = root.appending(component: String(index), directoryHint: .isDirectory)
      try files.createDirectory(at: directory, withIntermediateDirectories: false)
      directories[record.id] = directory
    }

    let first = try await restore(
      store, directories: directories, expectedSettings: imported.settings, save: true)
    let reopened = ProfileStore(archive)
    let saved = try await reopened.load()
    let pieces = try compare(imported, saved: saved, snapshot: first)
    let second = try await restore(
      reopened, directories: directories, expectedSettings: imported.settings, save: false)
    guard first == second else {
      throw VerificationFailure("Session contents or queue order changed after restart.")
    }

    let transfers = first.torrents
    let backend =
      switch input.source {
      case .legacy: "Legacy"
      case .sqlite: "SQLite"
      }
    let total = transfers.count
    let stopped = transfers.count(where: \.isStopped)
    let pending = transfers.count { $0.state == .fetchingMetadata }
    let configuration =
      input.configuration == nil ? "    No settings folder supplied" : " (verified after restart)"
    let skipped = report.settings.count
    let extensions = report.torrentFields.count
    let breakdown = skipped == 0 ? "" : "\n" + SkippedSettings(report.settings).summary
    return """
      PASS  \(backend) migration and offline restart
      \(total) \(total == 1 ? "torrent" : "torrents")    \(stopped) stopped    \(pending) pending metadata
      Categories  \(imported.categories.count)    Tags  \(imported.tags.count)    Settings  \(imported.settings.count)\(configuration)
      Unsupported fields  \(skipped + extensions)    Skipped settings  \(skipped)    Unrecognized torrent fields  \(extensions)\(breakdown)
      Recorded complete pieces  \(pieces)    Download contents were not checked.
      Verified recorded queue order, identities, metadata, resume records, limits and priorities.
      Interrupted import rolled back. Source files unchanged  \(before.fileCount)
      """
  }

  // No listeners, peers, imported paths or stored bookmarks. Compare before polling
  // asynchronous recheck events so both snapshots describe the restored queue.
  private func restore(
    _ store: ProfileStore, directories: [String: URL], expectedSettings: [String: String],
    save: Bool
  ) async throws -> SessionSnapshot {
    let session = TorrentSession.offline()
    do {
      try await store.restore(into: session, directories: directories)
      guard await session.archivedSettings == expectedSettings else {
        throw VerificationFailure("Archived settings changed during session restore.")
      }
      let snapshot = await session.snapshot
      if save { try await store.save(session) }
      await session.shutdown()
      return snapshot
    } catch {
      await session.shutdown()
      throw error
    }
  }

  /// Check each transfer against its original native policy and the entire persisted archive.
  /// New checkpoints describe empty test folders. Original progress must survive verbatim.
  func compare(_ imported: LibraryProfile, saved: LibraryProfile, snapshot: SessionSnapshot) throws
    -> Int
  {
    guard imported.queue.count == saved.queue.count, imported.queue.count == snapshot.torrents.count
    else { throw VerificationFailure("Torrent count changed during restore.") }
    var expected = imported
    var pieces = 0
    for (index, record) in imported.queue.enumerated() {
      try Task.checkCancellation()
      let torrent = snapshot.torrents[index]
      let inspection = try ResumeInspection.read(record.resume)
      pieces += inspection.recordedPieces
      var policy = inspection.policy
      if let stopped = record.imported?.stopped { policy.stopped = stopped }
      let fallback: FilePriority = policy.priorities.isEmpty ? .normal : .ignored
      guard torrent.hashes.profileKeys.contains(record.id),
        torrent.category == record.category, torrent.tags == record.tags,
        torrent.name == record.imported?.name, torrent.comment == record.imported?.comment,
        torrent.isStopped == policy.stopped, torrent.downloadLimit == policy.downloadLimit,
        torrent.uploadLimit == policy.uploadLimit, torrent.trackers.isEmpty,
        torrent.files.allSatisfy({ $0.priority == (policy.priorities[$0.index] ?? fallback) })
      else {
        throw VerificationFailure(
          "Identity or transfer settings changed at queue position \(index + 1).")
      }
      // Native padding files are hidden. Magnets retain the pending selection verbatim.
      if !torrent.files.isEmpty {
        policy.priorities = Dictionary(
          uniqueKeysWithValues: torrent.files.map { ($0.index, $0.priority) })
      }
      expected.queue[index].policy = policy
      expected.queue[index].originalResume = record.resume
      expected.queue[index].resume = saved.queue[index].resume
    }
    guard saved == expected else {
      throw VerificationFailure(
        "The checkpoint changed imported settings, metadata, order or original resume data.")
    }
    return pieces
  }
}
