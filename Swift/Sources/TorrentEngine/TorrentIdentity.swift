import CLibtorrent
import Foundation

/// Errors deliberately omit potentially sensitive torrent and tracker data.
public enum EngineError: Error {
  case invalidMetadata, invalidMagnet, invalidResumeData
  case closed, nativeFailure, busy, timedOut
}

/// The complete v1 and/or v2 info hashes. A hybrid has both.
public struct TorrentIdentity: Sendable, Hashable {
  public let v1: Data?
  public let v2: Data?

  /// Parses the bytes of a torrent file without performing I/O.
  public init(metadata: Data) throws {
    try self.init(input: metadata, magnet: false)
  }

  /// Extracts the exact topics without resolving peers or trackers.
  public init(magnet: String) throws {
    try self.init(input: Data(magnet.utf8), magnet: true)
  }

  private init(input: Data, magnet: Bool) throws {
    guard let hashes = qbt_copy_identity(input as CFData, magnet) as Data? else {
      throw magnet ? EngineError.invalidMagnet : EngineError.invalidMetadata
    }
    try self.init(hashes: hashes)
  }

  init(hashes: Data) throws {
    guard [20, 32, 52].contains(hashes.count) else { throw EngineError.invalidMetadata }
    v1 = hashes.count == 32 ? nil : hashes.prefix(20)
    v2 = hashes.count == 20 ? nil : hashes.suffix(32)
  }
}
