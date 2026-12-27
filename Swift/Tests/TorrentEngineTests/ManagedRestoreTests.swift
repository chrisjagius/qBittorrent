import CryptoKit
import Foundation
import ProbeSupport
import Testing
import TorrentCore

@testable import TorrentEngine

@Suite("Native profile recovery", .timeLimit(.minutes(1)))
struct ManagedRestoreTests {
  @Test("Restore a stopped transfer and its policy without network access")
  func stopped() async throws { try await NativeHarness().stopped() }

  @Test("Accept the /private/tmp spelling of a granted directory on add and restore")
  func privateTemporaryDirectory() async throws {
    try await NativeHarness(root: URL(filePath: "/private/tmp")).stopped()
  }

  @Test("Hash the restored bytes before trusting progress", arguments: [0, 1, 2])
  func recheck(pieces: Int) async throws { try await NativeHarness().recheck(pieces: pieces) }

  @Test("A hybrid permits an old v1-only record and rejects a conflicting v2 hash")
  func hybrid() async throws { try await NativeHarness().hybrid() }

  @Test("Recover magnet topics before metadata is available")
  func pendingMagnet() async throws { try await NativeHarness().pendingMagnet() }

  @Test("An existing layout cannot share a subdirectory with another transfer")
  func nested() async throws { try await NativeHarness().nested() }

  @Test("Reject mismatched identities and untrusted filesystem entries")
  func invalid() async throws { try await NativeHarness().invalid() }
}

private actor NativeHarness {
  // This actor retains its serial executor for native and filesystem calls.
  private let executor = DispatchSerialQueue(label: "TorrentEngineTests.restore")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe executor.asUnownedSerialExecutor()
  }

  let directory: URL
  let files = FileManager.default
  let fixture = Fixture(pieceCount: 2)
  let id = TorrentID(1)

  init(root: URL = URL.temporaryDirectory.resolvingSymlinksInPath()) {
    directory = root.appending(component: UUID().uuidString)
  }

  func stopped() throws {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let original = ManagedEngine(offline: true)
    defer { original.shutdown() }
    _ = try original.add(.metadata(fixture.metadata), id: id, directory: directory, stopped: true)
    try original.perform(.limits(download: 65536, upload: 16384), on: id)
    let checkpoint = try original.checkpoint(id)
    original.shutdown()
    let restored = ManagedEngine(offline: true)
    defer { restored.shutdown() }
    let policy = try restored.policy(from: checkpoint)
    #expect(policy.stopped)
    #expect(policy.downloadLimit == 65536)
    #expect(policy.uploadLimit == 16384)
    let source = try restored.source(from: checkpoint)
    #expect(try restored.identify(source) == original.identify(.metadata(fixture.metadata)))
    let path = directory.appending(component: "payload.bin")
    try fixture.payload.write(to: path)
    let layout = try restored.restore(
      source, resume: checkpoint, id: id, directory: directory, stopped: true)
    #expect(layout.map(\.path) == ["payload.bin"])
    #expect(try Data(contentsOf: path) == fixture.payload)
  }

  func nested() throws {
    let header =
      "d4:infod5:filesld6:lengthi1e4:pathl1:aeed6:lengthi1e4:pathl1:beee4:name4:pair12:piece lengthi16384e6:pieces20:"
    let source = TorrentSource.metadata(
      Data(header.utf8) + Data(repeating: 3, count: 20) + Data("7:privatei1eee".utf8))
    let child = directory.appending(component: "pair")
    try files.createDirectory(at: child, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    let engine = ManagedEngine(offline: true)
    defer { engine.shutdown() }
    let hash = try #require(engine.identify(source).v1)
    let resume =
      Data("d11:file-format22:libtorrent resume file9:info-hash20:".utf8) + hash + Data("e".utf8)
    _ = try engine.restore(source, resume: resume, id: id, directory: directory, stopped: true)
    do {
      _ = try engine.add(
        .metadata(fixture.metadata), id: TorrentID(2), directory: child, stopped: true)
      Issue.record("Allowed overlapping download trees")
    } catch SessionError.invalidInput {}
  }

  func invalid() throws {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let original = ManagedEngine(offline: true)
    defer { original.shutdown() }
    let source = TorrentSource.metadata(fixture.metadata)
    _ = try original.add(source, id: id, directory: directory, stopped: true)
    let checkpoint = try original.checkpoint(id)
    original.shutdown()
    let restored = ManagedEngine(offline: true)
    defer { restored.shutdown() }
    do {
      _ = try restored.restore(
        .metadata(Fixture(pieceCount: 3).metadata), resume: checkpoint, id: id,
        directory: directory, stopped: true)
      Issue.record("Accepted invalid checkpoint")
    } catch EngineError.invalidResumeData {}
    do {
      _ = try restored.source(from: Data("bad".utf8))
      Issue.record("Accepted invalid checkpoint")
    } catch EngineError.invalidResumeData {}
    let path = directory.appending(component: "payload.bin")
    let outside = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try fixture.payload.write(to: outside)
    defer { try? files.removeItem(at: outside) }
    try files.createSymbolicLink(at: path, withDestinationURL: outside)
    do {
      _ = try restored.restore(
        source, resume: checkpoint, id: id, directory: directory, stopped: true)
      Issue.record("Accepted invalid checkpoint")
    } catch EngineError.invalidResumeData {}
    try files.removeItem(at: path)
    try files.linkItem(at: outside, to: path)
    do {
      _ = try restored.restore(
        source, resume: checkpoint, id: id, directory: directory, stopped: true)
      Issue.record("Accepted invalid checkpoint")
    } catch EngineError.invalidResumeData {}
    #expect(try Data(contentsOf: outside) == fixture.payload)
  }

  func hybrid() throws {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let engine = ManagedEngine(offline: true)
    defer { engine.shutdown() }
    let byte = Data([42])
    var metadata = Data("d4:infod9:file treed1:xd0:d6:lengthi1e11:pieces root32:".utf8)
    metadata += Data(SHA256.hash(data: byte))
    metadata += Data(
      "eee6:lengthi1e12:meta versioni2e4:name1:x12:piece lengthi16384e6:pieces20:".utf8)
    metadata += Data(Insecure.SHA1.hash(data: byte))
    metadata += Data("ee".utf8)
    let source = TorrentSource.metadata(metadata)
    let hashes = try engine.identify(source)
    let hash = try #require(hashes.v1)
    let prefix = Data("d11:file-format22:libtorrent resume file9:info-hash20:".utf8) + hash
    let conflict =
      prefix + Data("10:info-hash232:".utf8) + Data(repeating: 1, count: 32) + Data("e".utf8)
    do {
      _ = try engine.restore(source, resume: conflict, id: id, directory: directory, stopped: true)
      Issue.record("Discarded a conflicting v2 hash")
    } catch EngineError.invalidResumeData {}
    let layout = try engine.restore(
      source, resume: prefix + Data("e".utf8), id: id, directory: directory, stopped: true)
    #expect(layout.map(\.path) == ["x"])
    let checkpoint = try engine.checkpoint(id)
    let restored = try engine.source(from: checkpoint)
    #expect(try engine.identify(restored) == hashes)
  }

  func pendingMagnet() throws {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let engine = ManagedEngine(offline: true)
    defer { engine.shutdown() }
    let topic = String(repeating: "a", count: 40)
    let source = TorrentSource.magnet("magnet:?xt=urn:btih:" + topic)
    _ = try engine.add(source, id: id, directory: directory, stopped: true)
    let checkpoint = try engine.checkpoint(id)
    let restored = try engine.source(from: checkpoint)
    #expect(try engine.identify(source) == engine.identify(restored))
    guard case .magnet = restored else {
      Issue.record("Unexpected metadata")
      return
    }
  }

  func recheck(pieces: Int) async throws {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let empty = TorrentSession.offline()
    let original = TorrentSession.offline()
    let restored = TorrentSession.offline()
    do {
      try await empty.add(.metadata(fixture.metadata), to: directory)
      let initial = try await empty.checkpoint()
      let initialKey = try #require(initial.queue.first?.id)
      await empty.shutdown()
      let path = directory.appending(component: "payload.bin")
      try fixture.payload.write(to: path)
      try await original.restore(initial, directories: [initialKey: directory])
      try await verify(original, expected: 2)
      let profile = try await original.checkpoint()
      let key = try #require(profile.queue.first?.id)
      await original.shutdown()
      if pieces == 0 { try files.removeItem(at: path) }
      if pieces == 1 { try fixture.payload.prefix(16384).write(to: path) }
      try await restored.restore(profile, directories: [key: directory])
      try await verify(restored, expected: pieces)
    } catch {
      await empty.shutdown()
      await original.shutdown()
      await restored.shutdown()
      throw error
    }
    await restored.shutdown()
  }

  private func verify(_ session: TorrentSession, expected: Int) async throws {
    var checked = false
    while true {
      switch try await session.nextEvent() {
      case .checked: checked = true
      case .finished:
        #expect(expected == 2)
        return
      case .progress(_, let bytes) where checked && expected < 2:
        #expect(bytes == Int64(16384 * expected))
        return
      case .failed, .sessionFailure: throw EngineError.nativeFailure
      default: break
      }
    }
  }
}
