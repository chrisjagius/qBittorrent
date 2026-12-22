import Foundation

/// The session owns this engine exclusively on its serial executor.
/// No command may suspend or call back into the session.
package protocol SessionEngine: AnyObject {
  func identify(_ source: TorrentSource) throws -> InfoHashes
  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  /// Enable payload requests only after the core has checked all discovered hashes.
  func acceptMetadata(for id: TorrentID) throws
  func move(_ ids: [TorrentID], _ direction: QueueMove) throws
  func perform(_ command: TorrentCommand, on id: TorrentID) throws
  /// Returns one batch after a bounded wait.
  func poll() throws -> [SessionEvent]
  func shutdown()
}
