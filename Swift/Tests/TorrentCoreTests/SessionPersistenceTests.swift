import Foundation
import Testing

@testable import TorrentCore

@Suite("Managed library restarts", .timeLimit(.minutes(1)))
struct SessionPersistenceTests {
  private let folder = URL.temporaryDirectory
  private func key(_ value: UInt8) -> String { String(repeating: "0" + String(value), count: 20) }

  @Test func roundTrip() async throws {
    let original = TorrentSession(engine: PersistentEngine())
    let first = try await original.add(.metadata(Data([1])), to: folder)
    let second = try await original.add(.metadata(Data([2])), to: folder, stopped: true)
    let local = try #require(Tracker(url: URL(string: "udp://127.0.0.1:8900/announce")))
    try await original.perform(.trackers([local]), on: first)
    try await original.perform(.limits(download: 123, upload: 456), on: first)
    try await original.perform(.priority(file: 0, .high), on: first)
    try await original.move([second], .top)
    let profile = try await original.checkpoint()
    #expect(profile.queue.map(\.id) == [key(2), key(1)])
    await original.shutdown()
    let reopened = TorrentSession(engine: PersistentEngine())
    try await reopened.restore(profile, directories: [key(2): folder, key(1): folder])
    let torrents = await reopened.snapshot.torrents
    #expect(torrents.map(\.isStopped) == [true, false])
    #expect(torrents.last?.downloadLimit == 123)
    #expect(torrents.last?.uploadLimit == 456)
    #expect(torrents.last?.trackers == [local])
    #expect(torrents.last?.files.first?.priority == .high)
    let saved = try await reopened.checkpoint()
    #expect(saved == profile)
    await reopened.shutdown()
  }
}

private final class PersistentEngine: RestoringEngine {
  var sources: [TorrentID: Data] = [:]
  var awaitingMetadata = false
  var priorities: [Int: FilePriority] = [0: .maximum]
  var failAt: TorrentID?
  var remainingCheckpoints: Int?
  func identify(_ source: TorrentSource) throws -> InfoHashes {
    if case .magnet = source, awaitingMetadata {
      return InfoHashes(v1: Data(repeating: 1, count: 20), v2: nil)
    }
    guard case .metadata(let bytes) = source, let byte = bytes.first else {
      throw SessionError.invalidInput
    }
    return InfoHashes(v1: Data(repeating: byte, count: 20), v2: nil)
  }
  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  {
    guard case .metadata(let data) = source else { throw SessionError.invalidInput }
    sources[id] = data
    return [TorrentFile(index: 0, path: "file", size: 2)]
  }
  func checkpoint(_ id: TorrentID) throws -> Data {
    if let remainingCheckpoints {
      guard remainingCheckpoints > 0 else { throw SessionError.invalidInput }
      self.remainingCheckpoints = remainingCheckpoints - 1
    }
    return try #require(sources[id])
  }
  func source(from resume: Data) throws -> TorrentSource {
    awaitingMetadata
      ? .magnet("magnet:?xt=urn:btih:" + String(repeating: "01", count: 20)) : .metadata(resume)
  }
  func policy(from resume: Data) throws -> ResumePolicy {
    ResumePolicy(stopped: false, downloadLimit: 100, uploadLimit: 101, priorities: priorities)
  }
  func restore(_ source: TorrentSource, resume: Data, id: TorrentID, directory: URL, stopped: Bool)
    throws -> [TorrentFile]
  {
    #expect(stopped)
    if id == failAt { throw SessionError.invalidInput }
    if case .magnet = source {
      sources[id] = resume
      return []
    }
    return try add(source, id: id, directory: directory, stopped: stopped)
  }
  func acceptMetadata(for id: TorrentID, files: [TorrentFile]) throws {}
  func perform(_ command: TorrentCommand, on id: TorrentID) throws {}
  func move(_ ids: [TorrentID], _ direction: QueueMove) throws {}
  func poll() throws -> [SessionEvent] {
    guard awaitingMetadata else { throw SessionError.invalidInput }
    awaitingMetadata = false
    return [
      .metadata(
        TorrentID(1), InfoHashes(v1: Data(repeating: 1, count: 20), v2: nil),
        [
          TorrentFile(index: 0, path: "first", size: 2),
          TorrentFile(index: 1, path: "second", size: 2),
        ])
    ]
  }
  func shutdown() { sources = [:] }
}

extension SessionPersistenceTests {
  @Test func importedPolicyAndRemoval() async throws {
    let saved = LibraryProfile.Record(
      id: key(1), resume: Data([1, 2]), category: "work", tags: ["tag"],
      fields: ["extra": Data([3])],
      imported: ImportedTorrent(stopped: true, name: "Title", comment: "Comment"))
    let library = LibraryProfile(
      settings: ["a": "b"], categories: ["work"], tags: ["tag"], queue: [saved])
    let session = TorrentSession(engine: PersistentEngine())
    try await session.restore(library, directories: [key(1): folder])
    let first = try #require(await session.snapshot.torrents.first)
    #expect(first.isStopped)
    #expect(first.files.first?.priority == .maximum)
    #expect(first.downloadLimit == 100)
    #expect(first.category == "work")
    #expect(first.tags == ["tag"])
    #expect(first.name == "Title")
    #expect(first.comment == "Comment")
    try await session.perform(.start, on: first.id)
    let checkpoint = try await session.checkpoint()
    #expect(checkpoint.settings == library.settings)
    #expect(checkpoint.queue.first?.originalResume == saved.resume)
    #expect(checkpoint.queue.first?.fields == saved.fields)
    #expect(checkpoint.queue.first?.policy?.stopped == false)
    try await session.perform(.remove, on: first.id)
    let remaining = try await session.checkpoint()
    #expect(remaining.queue.isEmpty)
    #expect(remaining.tags == library.tags)
    await session.shutdown()
  }

  @Test func rollback() async throws {
    let session = TorrentSession(engine: PersistentEngine())
    let items = [UInt8(1), 2].map { LibraryProfile.Record(id: key($0), resume: Data([$0])) }
    let saved = LibraryProfile(queue: items)
    let directories = [key(1): folder, key(2): folder]
    await #expect(throws: SessionError.invalidInput) {
      try await session.restore(saved, directories: [:])
    }
    var invalid = saved
    invalid.queue[1].id = key(1)
    let duplicate = invalid
    await #expect(throws: SessionError.invalidInput) {
      try await session.restore(duplicate, directories: directories)
    }
    // Fail on the second admission, after the first paused torrent reached the engine.
    let engine = PersistentEngine()
    engine.failAt = TorrentID(2)
    let failing = TorrentSession(engine: engine)
    await #expect(throws: SessionError.invalidInput) {
      try await failing.restore(saved, directories: directories)
    }
    #expect(await failing.snapshot.torrents.isEmpty)
    await #expect(throws: SessionError.closed) { _ = try await failing.checkpoint() }
    try await session.restore(saved, directories: directories)
    await #expect(throws: SessionError.busy) {
      try await session.restore(saved, directories: directories)
    }
    #expect(await session.snapshot.torrents.count == 2)
    await session.shutdown()
  }
}

extension SessionPersistenceTests {
  @Test func unavailableBookmark() async throws {
    let session = TorrentSession(engine: PersistentEngine())
    let record = LibraryProfile.Record(id: key(1), resume: Data([1]), bookmark: Data([0, 1, 2]))
    let profile = LibraryProfile(queue: [record])
    await #expect(throws: (any Error).self) {
      try await session.restore(profile, directories: [:], useSavedBookmarks: true)
    }
    #expect(await session.snapshot.torrents.isEmpty)
    try await session.restore(profile, directories: [key(1): folder])
    let saved = try await session.checkpoint()
    #expect(saved.queue.first?.bookmark == nil)
    await session.shutdown()
  }

  @Test func freshWriterCannotReplaceExistingArchive() async throws {
    let target = folder.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: target) }
    let writer = ProfileStore(target)
    let first = TorrentSession(engine: PersistentEngine())
    try await first.add(.metadata(Data([2])), to: folder)
    try await writer.save(first)
    let before = try Data(contentsOf: target)
    let newStore = ProfileStore(target)
    let next = TorrentSession(engine: PersistentEngine())
    await #expect(throws: (any Error).self) { try await newStore.save(next) }
    await #expect(throws: SessionError.invalidInput) {
      try await newStore.restore(into: next, directories: [:])
    }
    await #expect(throws: (any Error).self) { try await newStore.save(next) }
    #expect(try Data(contentsOf: target) == before)
    #expect(try await newStore.recordIDs() == [key(2)])
    await first.shutdown()
    try await newStore.restore(into: next, directories: [key(2): folder])
    try await next.perform(.remove, on: TorrentID(1))
    try await newStore.save(next)
    #expect(try await newStore.recordIDs().isEmpty)
    await next.shutdown()
  }

  @Test func refuseMappedFiles() async throws {
    let session = TorrentSession(engine: PersistentEngine())
    let record = LibraryProfile.Record(
      id: key(1), resume: Data([1]), imported: ImportedTorrent(requiresPathMapping: true))
    let profile = LibraryProfile(queue: [record])
    await #expect(throws: SessionError.invalidInput) {
      try await session.restore(profile, directories: [key(1): folder])
    }
    #expect(await session.snapshot.torrents.isEmpty)
    await session.shutdown()
  }
}

extension SessionPersistenceTests {
  @Test func failedPeriodicCheckpointPreservesLastCompleteQueue() async throws {
    let target = folder.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: target) }
    let engine = PersistentEngine()
    // Two records saved once, then fail on the second record of the next tick.
    engine.remainingCheckpoints = 3
    let session = TorrentSession(engine: engine)
    try await session.add(.metadata(Data([1])), to: folder)
    try await session.add(.metadata(Data([2])), to: folder)
    let store = ProfileStore(target)
    await #expect(throws: ProfileStore.Failure.invalidInterval) {
      try await store.autosave(session, every: .zero)
    }
    await #expect(throws: SessionError.invalidInput) {
      try await store.autosave(session, every: .milliseconds(1))
    }
    await session.shutdown()
    #expect(try await ProfileStore(target).recordIDs() == [key(1), key(2)])
  }
}

extension SessionPersistenceTests {
  @Test("Restore a pending magnet before its two-file layout arrives", arguments: [true, false])
  func retainPendingFileSelectionUntilMetadataArrives(partial: Bool) async throws {
    let selection: [Int: FilePriority] = partial ? [0: .maximum] : [:]
    let expected: [FilePriority] = partial ? [.maximum, .ignored] : [.normal, .normal]
    let engine = PersistentEngine()
    engine.awaitingMetadata = true
    engine.priorities = selection
    let session = TorrentSession(engine: engine)
    let saved = LibraryProfile(queue: [.init(id: key(1), resume: Data([1]))])
    try await session.restore(saved, directories: [key(1): folder])
    let pending = try await session.checkpoint()
    await session.shutdown()
    #expect(pending.queue.first?.policy?.priorities == selection)

    let restartedEngine = PersistentEngine()
    restartedEngine.awaitingMetadata = true
    let restarted = TorrentSession(engine: restartedEngine)
    try await restarted.restore(pending, directories: [key(1): folder])
    let event = try await restarted.nextEvent()
    let checkpoint = try await restarted.checkpoint()
    await restarted.shutdown()
    guard case .metadata(_, _, let files) = event else {
      Issue.record("Expected metadata")
      return
    }
    #expect(files.map(\.priority) == expected)
    #expect(checkpoint.queue.first?.policy?.priorities == [0: expected[0], 1: expected[1]])
  }
}
