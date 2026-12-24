import Foundation
import TorrentCore
import TorrentEngine

package struct TransferProbe: Sendable {
  package let savedPieces: Int
  package let restoredPieces: Int
  package let verifiedBytes: Int

  /// Uses a unique child of the supplied directory and cleans it up after closing both engines.
  package static func run(in directory: URL) async throws -> Self {
    try await Workspace().transfer(in: directory)
  }
}

private actor Workspace {
  // Keep synchronous fixture I/O on a dedicated queue retained by this actor.
  private let queue = DispatchSerialQueue(label: "TorrentProbe.files")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }

  enum Failure: Error {
    case missingListener, missingPieces, contentMismatch
  }

  func transfer(in directory: URL) async throws -> TransferProbe {
    let root = directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    let source = root.appending(path: "seed/")
    let target = root.appending(path: "download/")
    let record = root.appending(path: "profile.plist")
    let files = FileManager.default
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let seed = LoopbackSession()
    let client = LoopbackSession()
    let result: TransferProbe
    do {
      try files.createDirectory(at: source, withIntermediateDirectories: false)
      try files.createDirectory(at: target, withIntermediateDirectories: false)
      let fixture = Fixture()
      try fixture.payload.write(to: source.appending(path: "payload.bin"))
      let port = try await seed.openListener()
      try await seed.add(metadata: fixture.metadata, directory: source)
      try await seed.wait(for: .checked)

      _ = try await client.openListener()
      try await client.add(metadata: fixture.metadata, directory: target, firstHalf: true)
      try await client.wait(for: .checked)
      try await client.connect(port: port)
      try await client.wait(for: .finished)
      try await client.pause()
      try await client.wait(for: .paused)
      let saved = try await client.pieceCount()
      guard saved == 32 else { throw Failure.missingPieces }
      let checkpoint = try await client.checkpoint()
      guard let hash = try TorrentIdentity(metadata: fixture.metadata).v1 else {
        throw Failure.contentMismatch
      }
      let id = hash.map {
        ($0 < 16 ? "0" : "") + String($0, radix: 16)
      }.joined()
      try checkpoint.write(to: root.appending(component: id + ".fastresume"), options: .atomic)
      try fixture.metadata.write(to: root.appending(component: id + ".torrent"), options: .atomic)
      _ = try await ProfileStore(record).importCopy(.legacy(root))
      await client.shutdown()

      _ = try await client.openListener()
      let profile = try await ProfileStore(record).load()
      guard let restoredRecord = profile.queue.first, restoredRecord.id == id,
        let metadata = restoredRecord.metadata, metadata == fixture.metadata,
        restoredRecord.resume == checkpoint
      else { throw Failure.contentMismatch }
      try await client.add(metadata: metadata, directory: target, resume: restoredRecord.resume)
      try await client.wait(for: .checked)
      let restored = try await client.pieceCount()
      guard restored == saved else { throw Failure.missingPieces }
      try await client.connect(port: port)
      try await client.wait(for: .finished)
      await client.shutdown()
      let payload = try Data(contentsOf: target.appending(path: "payload.bin"))
      guard payload == fixture.payload else { throw Failure.contentMismatch }
      result = TransferProbe(
        savedPieces: saved, restoredPieces: restored, verifiedBytes: payload.count)
    } catch {
      await client.shutdown()
      await seed.shutdown()
      try files.removeItem(at: root)
      throw error
    }
    await seed.shutdown()
    try files.removeItem(at: root)
    return result
  }
}

extension LoopbackSession {
  package func openListener() async throws -> UInt16 {
    try start()
    guard case .listening(let port) = try await nextEvent() else {
      throw Workspace.Failure.missingListener
    }
    return port
  }

  package func wait(for expected: Event) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while try await nextEvent(timeout: ContinuousClock.now.duration(to: deadline)) != expected {}
  }
}
