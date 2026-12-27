import Foundation

package struct LibraryProfile: Codable, Equatable, Sendable {
  package struct Record: Codable, Equatable, Sendable {
    package var id: String
    package var metadata: Data?
    package var resume: Data
    package var category = ""
    package var tags: [String] = []
    package var fields: [String: Data] = [:]
    package var bookmark: Data?
    package var imported: ImportedTorrent?
    package var originalResume: Data?
    package var policy: ResumePolicy?
  }
  package var settings: [String: String] = [:]
  package var categories: [String] = []
  package var tags: [String] = []
  package var queue: [Record] = []
  package var categoryOptions: Data?
}

/// One writer per private profile. Queue order is stored independently of engine IDs.
public actor ProfileStore {
  struct Archive: Codable {
    let version: Int
    let profile: LibraryProfile
  }
  /// Archive format and scheduling failures. File errors propagate separately.
  public enum Failure: Error { case unsupportedVersion, invalidRecord, invalidInterval }
  private let executor = SessionExecutor()
  // Retained for the lifetime of this actor, including all disk operations.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe executor.asUnownedSerialExecutor()
  }
  private let url: URL
  private let install: @Sendable (URL, URL) throws -> Void
  private weak var writer: TorrentSession?
  private var inFlight = false

  /// Use a file inside an existing private directory. Only one store may write this file.
  public init(_ url: URL) {
    self.init(url) { staging, destination in
      try FileManager.default.linkItem(at: staging, to: destination)
    }
  }

  package init(_ url: URL, install: @escaping @Sendable (URL, URL) throws -> Void) {
    self.url = url
    self.install = install
  }

  private func validate(_ profile: LibraryProfile) throws {
    var ids = Set<String>()
    for record in profile.queue {
      guard !record.id.isEmpty, !record.resume.isEmpty, ids.insert(record.id.lowercased()).inserted
      else { throw Failure.invalidRecord }
    }
  }

  private func encode(_ profile: LibraryProfile) throws -> Data {
    try validate(profile)
    return try PropertyListEncoder().encode(Archive(version: 2, profile: profile))
  }

  /// Publish a completed sibling file without ever replacing the import source or an existing archive.
  func publish(_ profile: LibraryProfile) throws {
    let data = try encode(profile)
    let staging = url.deletingLastPathComponent().appending(component: UUID().uuidString)
    try data.write(to: staging, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: staging) }
    try Task.checkCancellation()
    try install(staging, url)
  }

  package func save(_ profile: LibraryProfile) throws {
    let data = try encode(profile)
    try Task.checkCancellation()
    try data.write(to: url, options: .atomic)
  }

  package func load() throws -> LibraryProfile {
    let archive = try PropertyListDecoder().decode(Archive.self, from: Data(contentsOf: url))
    guard (1...2).contains(archive.version) else { throw Failure.unsupportedVersion }
    var profile = archive.profile
    try validate(profile)
    if archive.version == 1 {
      // V1 separated category and tags from raw SQLite columns, but did not
      // interpret the stopped override. Upgrade in memory only until a save.
      for index in profile.queue.indices {
        try Task.checkCancellation()
        let old = profile.queue[index]
        let sqlite = old.fields.keys.contains { !$0.hasPrefix("qBt-") }
        var reader = ResumeReader(bytes: old.resume)
        var unknown = Set<String>()
        let decoded = try reader.record(
          id: old.id, metadata: old.metadata,
          columns: sqlite ? old.fields : nil, unsupported: &unknown)
        profile.queue[index].imported = decoded.imported
      }
    }
    return profile
  }
}

extension ProfileStore {
  /// IDs used to supply destinations for restore, in persisted queue order.
  public func recordIDs() throws -> [String] {
    try load().queue.map(\.id)
  }

  /// Save one complete checkpoint. Only the session that created or successfully
  /// restored this archive through this store may replace it.
  public func save(_ session: TorrentSession) async throws {
    guard !inFlight else { throw SessionError.busy }
    inFlight = true
    defer { inFlight = false }
    let profile = try await session.checkpoint()
    if writer === session {
      try save(profile)
    } else {
      try publish(profile)
      writer = session
    }
  }

  /// Restore a new session using approved directories keyed by record ID.
  /// Opt into resolving stored bookmarks only for your own archive. Explicit directories
  /// override and clear saved bookmarks. Missing grants fail before admission.
  /// Discard the session on engine failure.
  public func restore(
    into session: TorrentSession, directories: [String: URL], useSavedBookmarks: Bool = false
  ) async throws {
    guard !inFlight else { throw SessionError.busy }
    inFlight = true
    defer { inFlight = false }
    let profile = try load()
    try await session.restore(
      profile, directories: directories, useSavedBookmarks: useSavedBookmarks)
    writer = session
  }

  /// Run in a caller-owned task. Cancel and await it before the final save and shutdown.
  public func autosave(_ session: TorrentSession, every interval: Duration) async throws {
    guard interval > .zero else { throw Failure.invalidInterval }
    while true {
      try await Task.sleep(for: interval)
      try await save(session)
    }
  }
}
