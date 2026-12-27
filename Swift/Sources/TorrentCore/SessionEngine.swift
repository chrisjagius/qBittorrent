import Foundation

/// The session owns this engine exclusively on its serial executor.
/// No command may suspend or call back into the session.
package protocol SessionEngine: AnyObject {
  func identify(_ source: TorrentSource) throws -> InfoHashes
  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  /// Enable payload requests only after the core has checked all discovered hashes.
  func acceptMetadata(for id: TorrentID, files: [TorrentFile]) throws
  func move(_ ids: [TorrentID], _ direction: QueueMove) throws
  func perform(_ command: TorrentCommand, on id: TorrentID) throws
  /// Returns one batch after a bounded wait.
  func poll() throws -> [SessionEvent]
  func shutdown()
}

/// Only the engine decodes native resume data. The core never grants access
/// to a destination or enables discovery based on its contents.
package protocol RestoringEngine: SessionEngine {
  func checkpoint(_ id: TorrentID) throws -> Data
  func source(from resume: Data) throws -> TorrentSource
  func policy(from resume: Data) throws -> ResumePolicy
  func restore(_ source: TorrentSource, resume: Data, id: TorrentID, directory: URL, stopped: Bool)
    throws -> [TorrentFile]
}

package struct ResumePolicy: Codable, Equatable, Sendable {
  package var stopped: Bool
  package var downloadLimit: Int32
  package var uploadLimit: Int32
  package var priorities: [Int: FilePriority]
  var trackers: [URL] = []

  package init(
    stopped: Bool, downloadLimit: Int32, uploadLimit: Int32, priorities: [Int: FilePriority]
  ) {
    self.stopped = stopped
    self.downloadLimit = downloadLimit
    self.uploadLimit = uploadLimit
    self.priorities = priorities
  }
}
