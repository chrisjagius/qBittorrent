import Foundation
import Testing
import TorrentCore

@Suite("Session policy", .timeLimit(.minutes(1)))
struct SessionTests {
  static let v1 = Data(repeating: 1, count: 20)
  static let v2 = Data(repeating: 2, count: 32)
  static let hybrid = InfoHashes(v1: v1, v2: v2)

  @Test("A matching full hash identifies a duplicate", arguments: [true, false])
  func duplicate(byV1: Bool) async throws {
    let alias = InfoHashes(v1: byV1 ? Self.v1 : nil, v2: byV1 ? nil : Self.v2)
    let session = TorrentSession(engine: ScriptedEngine(identities: [Self.hybrid, alias]))
    let original = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    await #expect(throws: SessionError.duplicate(original)) {
      try await session.add(.magnet(""), to: .temporaryDirectory)
    }
    #expect(await session.snapshot.torrents.map(\.id) == [original])
  }

  @Test("Stop and start are idempotent, recheck retains the queue slot and removal releases hashes")
  func lifecycle() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid, Self.hybrid])
    engine.expected = [.stop, .start, .recheck, .remove]
    let session = TorrentSession(engine: engine)
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    let initial = await session.snapshot
    try await session.perform(.stop, on: id)
    try await session.perform(.stop, on: id)
    #expect(await session.snapshot.torrents.first?.isStopped == true)
    #expect(initial.torrents.first?.isStopped == false)
    try await session.perform(.start, on: id)
    try await session.perform(.start, on: id)
    try await session.perform(.recheck, on: id)
    #expect(await session.snapshot.torrents.first?.state == .checking)
    try await session.perform(.remove, on: id)
    #expect(await session.snapshot.torrents.isEmpty)
    await #expect(throws: SessionError.unknownTorrent) { try await session.perform(.start, on: id) }
    let next = try await session.add(.metadata(Data()), to: .temporaryDirectory, stopped: true)
    #expect(next != id)
    #expect(await session.snapshot.torrents.first?.isStopped == true)
  }

  @Test("Failed engine commands leave snapshots unchanged")
  func failure() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    engine.expected = []
    let session = TorrentSession(engine: engine)
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    let initial = await session.snapshot
    await #expect(throws: SessionError.invalidInput) { try await session.perform(.remove, on: id) }
    #expect(await session.snapshot == initial)
  }

  // SessionImpl processes selected IDs in queue order for up/bottom and reverse
  // queue order for down/top, independent of the caller's selection order.
  @Test("Reference queue movement", arguments: QueueMove.allCases)
  func queue(_ move: QueueMove) async throws {
    let identities = (1...4).map { InfoHashes(v1: Data(repeating: UInt8($0), count: 20), v2: nil) }
    let session = TorrentSession(engine: ScriptedEngine(identities: identities))
    var ids: [TorrentID] = []
    for _ in identities {
      ids.append(try await session.add(.metadata(Data()), to: .temporaryDirectory))
    }
    let selected = move == .top || move == .bottom ? [ids[3], ids[1]] : [ids[2], ids[1]]
    try await session.move(Set(selected), move)
    let expected =
      switch move {
      case .up: [1, 2, 0, 3]
      case .down: [0, 3, 1, 2]
      case .top: [1, 3, 0, 2]
      case .bottom: [0, 2, 1, 3]
      }
    #expect(await session.snapshot.torrents.map(\.id) == expected.map { ids[$0] })
  }

  @Test("File, tracker and bandwidth edits validate before reaching the engine")
  func settings() async throws {
    let session = TorrentSession(engine: ScriptedEngine(identities: [Self.hybrid]))
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    let tracker = try #require(Tracker(url: URL(string: "udp://127.0.0.1:9000/announce")))
    for invalid in [
      TorrentCommand.priority(file: -1, .high), .priority(file: 1, .ignored),
      .trackers([tracker, tracker]), .limits(download: -1, upload: 0),
    ] {
      await #expect(throws: SessionError.invalidInput) {
        try await session.perform(invalid, on: id)
      }
    }
    try await session.perform(.trackers([tracker]), on: id)
    try await session.perform(.limits(download: 2048, upload: 0), on: id)
    try await session.perform(.priority(file: 0, .ignored), on: id)
    let torrent = try #require(await session.snapshot.torrents.first)
    #expect(torrent.files.first?.priority == .ignored)
    #expect(torrent.trackers == [tracker])
    #expect(torrent.downloadLimit == 2048)
    try await session.perform(.trackers([]), on: id)
    #expect(await session.snapshot.torrents.first?.trackers == [])
  }

  @Test(
    "Only explicit loopback UDP tracker endpoints",
    arguments: [
      "udp://example.invalid:1234", "udp://127.0.0.1:0", "udp://user@127.0.0.1:1234",
      "http://127.0.0.1:1234", "udp://127.0.0.1:65536",
    ])
  func invalidTracker(_ address: String) {
    #expect(Tracker(url: URL(string: address)) == nil)
  }

  @Test("Progress coalesces without overtaking completion or failure")
  func backpressure() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    let id = TorrentID(1)
    engine.events = (0..<10_000).map { .progress(id, completedBytes: Int64($0)) }
    engine.events += [.finished(id), .failed(id)]
    let session = TorrentSession(engine: engine)
    try await session.add(.metadata(Data()), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .progress(id, completedBytes: 9999))
    #expect(try await session.nextEvent() == .finished(id))
    #expect(await session.snapshot.torrents.first?.state == .finished)
    #expect(try await session.nextEvent() == .failed(id))
    #expect(await session.snapshot.torrents.first?.state == .failed)
  }

  @Test("Metadata enriches magnet hashes and stale events cannot affect a new add")
  func metadata() async throws {
    let alias = InfoHashes(v1: Self.v1, v2: nil)
    let engine = ScriptedEngine(identities: [alias, InfoHashes(v1: nil, v2: Self.v2), alias])
    let files = [TorrentFile(index: 0, path: "x", size: 12)]
    let metadata = SessionEvent.metadata(TorrentID(1), Self.hybrid, files)
    engine.events = [metadata, .finished(TorrentID(1)), .checked(TorrentID(2))]
    let session = TorrentSession(engine: engine)
    let id = try await session.add(.magnet(""), to: .temporaryDirectory)
    #expect(await session.snapshot.torrents.first?.state == .fetchingMetadata)
    #expect(try await session.nextEvent() == metadata)
    #expect(await session.snapshot.torrents.first?.files == files)
    await #expect(throws: SessionError.duplicate(id)) {
      try await session.add(.magnet(""), to: .temporaryDirectory)
    }
    try await session.perform(.remove, on: id)
    let second = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .checked(second))
    #expect(await session.snapshot.torrents.first?.state == .downloading)
  }

  @Test(
    "One pending read allows commands and responds to cancellation or shutdown",
    arguments: [true, false])
  func interrupt(cancel: Bool) async throws {
    // Fresh sessions exercise worker handoffs that a single run can miss under TSan.
    for _ in 0..<100 {
      try await interruptOnce(cancel: cancel)
    }
  }

  private func interruptOnce(cancel: Bool) async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    let (polled, signal) = AsyncStream<Void>.makeStream()
    engine.firstPoll = signal
    let session = TorrentSession(engine: engine)
    let read = Task { try await session.nextEvent() }
    defer { read.cancel() }
    // The first poll happens after the session reserves the reader slot.
    for await _ in polled { break }
    await #expect(throws: SessionError.busy) { try await session.nextEvent() }
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    if cancel {
      read.cancel()
      await #expect(throws: CancellationError.self) { try await read.value }
    } else {
      await session.shutdown()
      await #expect(throws: SessionError.closed) { try await read.value }
    }
    await session.shutdown()
    await session.shutdown()
    await #expect(throws: SessionError.closed) { try await session.perform(.stop, on: id) }
  }

  @Test("A late checked event cannot undo completion, and completed items leave the queue")
  func completion() async throws {
    let engine = ScriptedEngine(identities: [
      Self.hybrid, InfoHashes(v1: Data(repeating: 9, count: 20), v2: nil),
    ])
    let id = TorrentID(1)
    engine.events = [.finished(id), .checked(id)]
    let session = TorrentSession(engine: engine)
    try await session.add(.metadata(Data()), to: .temporaryDirectory)
    let other = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .finished(id))
    #expect(await session.snapshot.torrents.map(\.id) == [other, id])
    #expect(try await session.nextEvent() == .checked(id))
    #expect(await session.snapshot.torrents.last?.state == .finished)
    #expect(await session.snapshot.torrents.last?.completedBytes == 12)
  }

  @Test("Selecting more files resumes an incomplete transfer")
  func selection() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    engine.events = [.finished(TorrentID(1))]
    let session = TorrentSession(engine: engine)
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    try await session.perform(.priority(file: 0, .ignored), on: id)
    #expect(try await session.nextEvent() == .finished(id))
    try await session.perform(.priority(file: 0, .normal), on: id)
    #expect(await session.snapshot.torrents.first?.state == .downloading)
  }

  @Test("An identity conflict stops only the new magnet and keeps the original hashes reserved")
  func conflictingMetadata() async throws {
    let original = InfoHashes(v1: Self.v1, v2: nil)
    let incoming = InfoHashes(v1: nil, v2: Self.v2)
    let engine = ScriptedEngine(identities: [original, incoming, original])
    engine.events = [
      .metadata(TorrentID(2), Self.hybrid, [TorrentFile(index: 0, path: "x", size: 1)]),
      .checked(TorrentID(2)),
    ]
    let session = TorrentSession(engine: engine)
    let first = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    let second = try await session.add(.magnet(""), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .failed(second))
    #expect(await session.snapshot.torrents.last?.isStopped == true)
    await #expect(throws: SessionError.duplicate(first)) {
      try await session.add(.metadata(Data()), to: .temporaryDirectory)
    }
    await #expect(throws: SessionError.invalidInput) {
      try await session.perform(.start, on: second)
    }
  }

  @Test("Restart clears a recoverable engine error")
  func retry() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    engine.events = [.failed(TorrentID(1))]
    let session = TorrentSession(engine: engine)
    let id = try await session.add(.metadata(Data()), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .failed(id))
    try await session.perform(.start, on: id)
    #expect(await session.snapshot.torrents.first?.state == .downloading)
  }

  @Test("Global engine failures are delivered in order between torrent events")
  func engineFailure() async throws {
    let engine = ScriptedEngine(identities: [Self.hybrid])
    let id = TorrentID(1)
    engine.events = [.finished(id), .sessionFailure, .failed(id)]
    let session = TorrentSession(engine: engine)
    try await session.add(.metadata(Data()), to: .temporaryDirectory)
    #expect(try await session.nextEvent() == .finished(id))
    #expect(try await session.nextEvent() == .sessionFailure)
    #expect(try await session.nextEvent() == .failed(id))
  }
}
