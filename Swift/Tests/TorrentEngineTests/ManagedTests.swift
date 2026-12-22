import Foundation
import ProbeSupport
import Testing
import TorrentCore
import TorrentEngine

@Suite("Headless torrent session", .timeLimit(.minutes(1)))
struct ManagedTests {
  @Test(
    "Reject traversal, symlinks, occupied directories, unavailable paths and shared destinations")
  func destinations() async throws {
    try await Harness().checkDestinations()
  }

  @Test("Two-file metadata supports independent file selection and replacement of local trackers")
  func selection() async throws {
    try await Harness().selectFiles()
  }

  @Test("Multiple downloads share one engine, verify their bytes and retain content on removal")
  func transfers() async throws {
    try await Harness().run(magnet: false)
  }

  @Test("Retrieve metadata from a loopback peer before downloading")
  func magnet() async throws {
    try await Harness().run(magnet: true)
  }
}

private actor Harness {
  // Retain the executor while doing synchronous fixture I/O.
  private let queue = DispatchSerialQueue(label: "TorrentEngineTests.files")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }

  func selectFiles() async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let files = FileManager.default
    let session = TorrentSession.loopback()
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    do {
      let header =
        "d4:infod5:filesld6:lengthi1e4:pathl1:aeed6:lengthi1e4:pathl1:beee4:name4:pair12:piece lengthi16384e6:pieces20:"
      let metadata = Data(header.utf8) + Data(repeating: 3, count: 20) + Data("7:privatei1eee".utf8)
      let id = try await session.add(.metadata(metadata), to: root, stopped: true)
      let tracker = try #require(Tracker(url: URL(string: "udp://127.0.0.1:9000/announce")))
      try await session.perform(.trackers([tracker]), on: id)
      try await session.perform(.priority(file: 1, .ignored), on: id)
      let torrent = try #require(await session.snapshot.torrents.first)
      #expect(torrent.files.map(\.path) == ["pair/a", "pair/b"])
      #expect(torrent.files.map(\.priority) == [.normal, .ignored])
      #expect(torrent.trackers == [tracker])
      try await session.perform(.trackers([]), on: id)
      try await session.perform(.recheck, on: id)
      #expect(await session.snapshot.torrents.first?.isStopped == true)
    } catch {
      await session.shutdown()
      try files.removeItem(at: root)
      throw error
    }
    await session.shutdown()
    try files.removeItem(at: root)
  }

  func checkDestinations() async throws {
    let files = FileManager.default
    let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(
      component: UUID().uuidString)
    let empty = root.appending(path: "real/empty/")
    let link = root.appending(component: "link")
    let target = root.appending(component: "target")
    let client = TorrentSession.loopback()
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    do {
      try files.createDirectory(at: empty, withIntermediateDirectories: true)
      try files.createDirectory(at: target, withIntermediateDirectories: false)
      try files.createSymbolicLink(at: link, withDestinationURL: empty.deletingLastPathComponent())
      let source = TorrentSource.metadata(Fixture(pieceCount: 2).metadata)
      let invalid = [
        link, root, root.appending(path: "missing"), link.appending(component: "empty"),
        empty.appending(path: "../empty/"),
      ]
      for directory in invalid {
        await #expect(throws: (any Error).self) {
          try await client.add(source, to: directory, stopped: true)
        }
      }
      #expect(await client.snapshot.torrents.isEmpty)
      try await client.add(source, to: target, stopped: true)
      await #expect(throws: SessionError.invalidInput) {
        try await client.add(
          .metadata(Fixture(pieceCount: 3).metadata), to: target.appending(path: "/"), stopped: true
        )
      }
    } catch {
      await client.shutdown()
      try files.removeItem(at: root)
      throw error
    }
    await client.shutdown()
    try files.removeItem(at: root)
  }

  func run(magnet: Bool) async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let files = FileManager.default
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let client = TorrentSession.loopback()
    let seeds = (0..<(magnet ? 1 : 2)).map { _ in LoopbackSession() }
    do {
      try await transfer(in: root, client: client, seeds: seeds, magnet: magnet)
    } catch {
      await client.shutdown()
      for seed in seeds { await seed.shutdown() }
      try files.removeItem(at: root)
      throw error
    }
    await client.shutdown()
    for seed in seeds { await seed.shutdown() }
    try files.removeItem(at: root)
  }

  private func transfer(
    in root: URL, client: TorrentSession, seeds: [LoopbackSession], magnet: Bool
  ) async throws {
    var inputs: [TorrentID: (Fixture, URL, UInt16)] = [:]
    for (index, seed) in seeds.enumerated() {
      let fixture = Fixture(pieceCount: 8 + index, isPrivate: !magnet)
      let source = root.appending(component: "seed-\(index)")
      let target = root.appending(component: "target-\(index)")
      for directory in [source, target] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      }
      try fixture.payload.write(to: source.appending(component: "payload.bin"))
      let port = try await seed.openListener()
      try await seed.add(metadata: fixture.metadata, directory: source)
      try await seed.wait(for: .checked)
      let id: TorrentID
      if magnet {
        let hash = try #require(TorrentIdentity(metadata: fixture.metadata).v1)
        let topic = hash.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        id = try await client.add(.magnet("magnet:?xt=urn:btih:" + topic), to: target)
        #expect(await client.snapshot.torrents.first?.files.isEmpty == true)
        try await client.perform(.connectLoopback(port: port), on: id)
        while true {
          let event = try await client.nextEvent()
          if case .metadata(let owner, let hashes, let files) = event {
            #expect(owner == id)
            #expect(hashes.v1 == hash)
            #expect(files.first?.path == "payload.bin")
            break
          }
          if event == .failed(id) || event == .sessionFailure { throw EngineError.nativeFailure }
        }
      } else {
        id = try await client.add(.metadata(fixture.metadata), to: target, stopped: true)
      }
      inputs[id] = (fixture, target, port)
      try await client.perform(.limits(download: 1_048_576, upload: 0), on: id)
      try await client.perform(.priority(file: 0, .high), on: id)
    }
    let initial = await client.snapshot.torrents
    try #require(initial.count == seeds.count)
    #expect(initial[0].files.first?.size == Int64(131_072))
    if !magnet { try await client.move([initial[1].id], .top) }
    #expect(await client.snapshot.torrents == initial.reversed())
    for torrent in initial { try await client.perform(.start, on: torrent.id) }
    var finished = Set<TorrentID>()
    while finished.count != inputs.count {
      switch try await client.nextEvent() {
      case .checked(let id):
        let input = try #require(inputs[id])
        try await client.perform(.connectLoopback(port: input.2), on: id)
      case .finished(let id): finished.insert(id)
      case .failed, .sessionFailure: throw EngineError.nativeFailure
      default: break
      }
    }
    for id in finished {
      let (fixture, target, _) = try #require(inputs[id])
      try await client.perform(.recheck, on: id)
      while true {
        let event = try await client.nextEvent()
        if event == .checked(id) { break }
        if event == .failed(id) || event == .sessionFailure { throw EngineError.nativeFailure }
      }
      try await client.perform(.stop, on: id)
      try await client.perform(.remove, on: id)
      let data = try Data(contentsOf: target.appending(component: "payload.bin"))
      #expect(data == fixture.payload)
    }
    #expect(await client.snapshot.torrents.isEmpty)
  }
}
