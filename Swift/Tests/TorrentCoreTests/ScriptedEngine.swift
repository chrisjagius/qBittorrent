import Foundation
import TorrentCore

final class ScriptedEngine: SessionEngine {
  var identities: [InfoHashes]
  init(identities: [InfoHashes]) { self.identities = identities }

  func identify(_ source: TorrentSource) throws -> InfoHashes {
    guard !identities.isEmpty else { throw SessionError.invalidInput }
    return identities.removeFirst()
  }

  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  {
    if case .magnet = source { return [] }
    return [TorrentFile(index: 0, path: "x", size: 12)]
  }
  func acceptMetadata(for id: TorrentID, files: [TorrentFile]) throws {}
  func move(_ ids: [TorrentID], _ direction: QueueMove) throws {}
  var expected: [TorrentCommand]?
  func perform(_ command: TorrentCommand, on id: TorrentID) throws {
    if let expected, expected.first != command { throw SessionError.invalidInput }
    expected?.removeFirst()
  }
  var events: [SessionEvent] = []
  var firstPoll: AsyncStream<Void>.Continuation?

  func poll() throws -> [SessionEvent] {
    if let firstPoll {
      self.firstPoll = nil
      firstPoll.yield()
      firstPoll.finish()
    }
    defer { events = [] }
    return events
  }
  func shutdown() {}
}
