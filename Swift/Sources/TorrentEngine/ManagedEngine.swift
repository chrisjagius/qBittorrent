import CLibtorrent
import Foundation
import TorrentCore

extension TorrentSession {
  /// Creates a headless session limited to explicit local peers.
  public static func loopback() -> TorrentSession { TorrentSession(engine: ManagedEngine()) }
}

// The session actor is the sole owner. Calls borrow the pointer synchronously,
// and all strings, files and alerts are copied before returning to the actor.
@safe private final class ManagedEngine: SessionEngine {
  func identify(_ source: TorrentSource) throws -> InfoHashes {
    let identity =
      switch source {
      case .magnet(let text): try TorrentIdentity(magnet: text)
      case .metadata(let data): try TorrentIdentity(metadata: data)
      }
    return InfoHashes(v1: identity.v1, v2: identity.v2)
  }

  private var manager: QBTManagerRef?
  private var destinations: [TorrentID: DirectoryID] = [:]

  deinit { shutdown() }

  func shutdown() {
    if let manager = unsafe manager {
      unsafe qbt_manager_destroy(manager)
      unsafe self.manager = nil
    }
  }

  private func open() throws {
    if unsafe manager == nil {
      guard let pointer = unsafe qbt_manager_create() else { throw EngineError.nativeFailure }
      unsafe manager = pointer
    }
  }

  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  {
    let destination = try DirectoryID(directory)
    guard !destinations.values.contains(destination) else { throw SessionError.invalidInput }
    try open()
    guard let manager = unsafe manager else { throw EngineError.closed }
    let input: Data
    let magnet: Bool
    switch source {
    case .metadata(let data):
      input = data
      magnet = false
    case .magnet(let text):
      input = Data(text.utf8)
      magnet = true
    }
    let result = unsafe qbt_manager_add(
      manager, id.value, input as CFData, magnet,
      directory.path(percentEncoded: false) as CFString, stopped)
    switch result {
    case .success: break
    case .metadata: throw EngineError.invalidMetadata
    default: throw EngineError.nativeFailure
    }
    destinations[id] = destination
    if magnet { return [] }
    do {
      return try files(for: id)
    } catch {
      try perform(.remove, on: id)
      throw error
    }
  }

  private func files(for id: TorrentID) throws -> [TorrentFile] {
    guard let manager = unsafe manager else { throw EngineError.closed }
    let count = unsafe qbt_file_count(manager, id.value)
    guard count > 0 else { throw EngineError.invalidMetadata }
    var files: [TorrentFile] = []
    for index in 0..<count {
      let size = unsafe qbt_file_size(manager, id.value, index)
      if size == -1 { continue }
      guard size >= 0, let path = unsafe qbt_copy_path(manager, id.value, index) else {
        throw EngineError.invalidMetadata
      }
      files.append(TorrentFile(index: Int(index), path: path as String, size: size))
    }
    guard !files.isEmpty else { throw EngineError.invalidMetadata }
    return files
  }

  func acceptMetadata(for id: TorrentID) throws {
    guard let manager = unsafe manager,
      unsafe qbt_command(manager, id.value, .acceptMetadata)
    else {
      throw EngineError.nativeFailure
    }
  }

  func perform(_ command: TorrentCommand, on id: TorrentID) throws {
    guard let manager = unsafe manager else { throw EngineError.closed }
    let key = id.value
    let success: Bool
    switch command {
    case .start: success = unsafe qbt_command(manager, key, .start)
    case .stop: success = unsafe qbt_command(manager, key, .stop)
    case .recheck: success = unsafe qbt_command(manager, key, .recheck)
    case .remove:
      success = unsafe qbt_command(manager, key, .remove)
      if success { destinations[id] = nil }
    case .connectLoopback(let port): success = unsafe qbt_peer(manager, key, port)
    case .priority(let index, let priority):
      guard let file = Int32(exactly: index) else { throw SessionError.invalidInput }
      success = unsafe qbt_priority(manager, key, file, priority.rawValue)
    case .limits(let download, let upload):
      success = unsafe qbt_limits(manager, key, download, upload)
    case .trackers(let trackers):
      let urls = trackers.map { $0.url.absoluteString }
      success = unsafe qbt_trackers(manager, key, urls as CFArray)
    }
    guard success else { throw EngineError.nativeFailure }
  }

  func move(_ ids: [TorrentID], _ direction: QueueMove) throws {
    guard let manager = unsafe manager else { throw EngineError.closed }
    let command: QBTCommand =
      switch direction {
      case .up: .up
      case .down: .down
      case .top: .top
      case .bottom: .bottom
      }
    for id in ids {
      guard unsafe qbt_command(manager, id.value, command) else { throw EngineError.nativeFailure }
    }
  }

  func poll() throws -> [SessionEvent] {
    try open()
    guard let manager = unsafe manager else { throw EngineError.closed }
    var events: [SessionEvent] = []
    var event = unsafe qbt_next(manager, true)
    while event.kind != .idle {
      let id = TorrentID(event.id)
      switch event.kind {
      case .metadata:
        do {
          guard let data = unsafe qbt_copy_hashes(manager, event.id) else {
            throw EngineError.invalidMetadata
          }
          let identity = try TorrentIdentity(hashes: data as Data)
          let hashes = InfoHashes(v1: identity.v1, v2: identity.v2)
          events.append(.metadata(id, hashes, try files(for: id)))
        } catch {
          // Keep other transfers' events in the batch. The failed magnet
          // remains in metadata-only mode until it is removed.
          events.append(.failed(id))
        }
      case .checked: events.append(.checked(id))
      case .progress: events.append(.progress(id, completedBytes: event.bytes))
      case .finished: events.append(.finished(id))
      case .failure where event.id != 0: events.append(.failed(id))
      default: events.append(.sessionFailure)
      }
      event = unsafe qbt_next(manager, false)
    }
    return events
  }
}

// One caller-owned, empty directory per transfer. Compare device and inode so
// case-insensitive spellings and trailing slashes cannot bypass exclusivity.
private struct DirectoryID: Equatable {
  let device: UInt64
  let inode: UInt64

  init(_ directory: URL) throws {
    let path = directory.path(percentEncoded: false)
    guard directory.isFileURL, directory.host()?.isEmpty != false, path.hasPrefix("/"),
      !path.utf8.contains(0), !path.split(separator: "/").contains("..")
    else { throw SessionError.invalidInput }

    let files = FileManager.default
    let resolved = directory.resolvingSymlinksInPath().path(percentEncoded: false)
    guard resolved.split(separator: "/") == path.split(separator: "/") else {
      throw SessionError.invalidInput
    }
    let attributes = try files.attributesOfItem(atPath: path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
      let device = attributes[.systemNumber] as? NSNumber,
      let inode = attributes[.systemFileNumber] as? NSNumber,
      try files.contentsOfDirectory(atPath: path).isEmpty
    else { throw SessionError.invalidInput }
    self.device = device.uint64Value
    self.inode = inode.uint64Value
  }
}
