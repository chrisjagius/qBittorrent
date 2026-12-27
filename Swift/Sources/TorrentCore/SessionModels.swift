import Foundation

/// An input supplied by the caller. Parsing never starts discovery.
public enum TorrentSource: Sendable {
  case metadata(Data)
  case magnet(String)
}

/// Complete hashes reported by the engine, including both halves of a hybrid.
public struct InfoHashes: Sendable, Equatable {
  public let v1: Data?
  public let v2: Data?

  var all: [Data] { [v1, v2].compactMap { $0 } }

  package init(v1: Data?, v2: Data?) {
    self.v1 = v1
    self.v2 = v2
  }
}

/// A session-local identifier that is never recycled after removal.
public struct TorrentID: Sendable, Hashable {
  package let value: UInt64
  package init(_ value: UInt64) { self.value = value }
}

/// A point-in-time view of a single transfer.
public struct TorrentSnapshot: Identifiable, Sendable, Equatable {
  public let id: TorrentID
  public internal(set) var hashes: InfoHashes
  public internal(set) var isStopped: Bool
  public internal(set) var state: TorrentState
  public internal(set) var files: [TorrentFile]
  public internal(set) var name = ""
  public internal(set) var comment = ""
  public internal(set) var category = ""
  public internal(set) var tags: [String] = []
  public internal(set) var completedBytes: Int64 = 0
  public internal(set) var trackers: [Tracker] = []
  public internal(set) var downloadLimit: Int32 = 0
  public internal(set) var uploadLimit: Int32 = 0
}

/// An ordered view of the session, independent of subsequent commands.
public struct SessionSnapshot: Sendable, Equatable {
  public let torrents: [TorrentSnapshot]
}

/// Session errors omit sensitive paths and source data.
public enum SessionError: Error, Equatable {
  case duplicate(TorrentID)
  case unknownTorrent, closed, busy, invalidInput
}

/// Removal always detaches a torrent and preserves all files.
public enum TorrentCommand: Sendable, Equatable {
  case start, stop, recheck, remove
  /// Connect to an explicitly selected local peer.
  case connectLoopback(port: UInt16)
  case priority(file: Int, FilePriority)
  case trackers([Tracker])
  /// Bytes per second. Zero removes the limit.
  case limits(download: Int32, upload: Int32)
}

/// Current engine activity, independent of the user's stopped setting.
public enum TorrentState: Sendable {
  case fetchingMetadata, checking, downloading, finished, failed
}

/// Queue movements in the reference client's selection order.
public enum QueueMove: Sendable, CaseIterable { case up, down, top, bottom }

/// Values follow the qBittorrent download priority scale.
public enum FilePriority: UInt8, Codable, Sendable {
  case ignored = 0
  case normal = 1
  case high = 6
  case maximum = 7
}

/// A metadata path for display, with its native index (padding is hidden).
public struct TorrentFile: Sendable, Equatable {
  public let index: Int
  public let path: String
  public let size: Int64
  public internal(set) var priority: FilePriority = .normal

  package init(index: Int, path: String, size: Int64) {
    self.index = index
    self.path = path
    self.size = size
  }
}

/// An explicit tracker. Discovery remains restricted to loopback in this phase.
public struct Tracker: Sendable, Hashable {
  public let url: URL
  public init?(url: URL?) {
    guard let url, url.scheme == "udp", url.host(percentEncoded: true) == "127.0.0.1",
      url.user() == nil, url.password() == nil, let port = url.port, (1...65535).contains(port),
      url.absoluteString.hasPrefix("udp://127.0.0.1:\(port)"), url.fragment() == nil
    else { return nil }
    self.url = url
  }
}

/// Ordered engine notifications. Progress may skip intermediate byte counts.
public enum SessionEvent: Sendable, Equatable {
  case metadata(TorrentID, InfoHashes, [TorrentFile])
  case checked(TorrentID)
  case progress(TorrentID, completedBytes: Int64)
  case finished(TorrentID)
  case failed(TorrentID)
  /// The session reported a global failure, including native alert overflow.
  case sessionFailure
}

extension SessionEvent {
  var id: TorrentID? {
    switch self {
    case .sessionFailure: nil
    case .metadata(let id, _, _), .checked(let id), .progress(let id, _),
      .finished(let id), .failed(let id):
      id
    }
  }
}

extension Array where Element == SessionEvent {
  /// Keep the last sample per torrent between lifecycle events in delivery order.
  func coalesced() -> Self {
    var seen = Set<TorrentID>()
    var result: Self = []
    for event in reversed() {
      if case .progress(let id, _) = event {
        guard seen.insert(id).inserted else { continue }
      } else {
        seen.removeAll(keepingCapacity: true)
      }
      result.append(event)
    }
    return result.reversed()
  }
}
