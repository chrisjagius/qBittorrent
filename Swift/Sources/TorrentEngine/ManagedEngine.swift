import CLibtorrent
import Foundation
import TorrentCore

extension TorrentSession {
  /// Creates a headless session limited to explicit local peers.
  public static func loopback() -> TorrentSession { TorrentSession(engine: ManagedEngine()) }

  /// A managed session for local verification with listeners and peers disabled.
  package static func offline() -> TorrentSession {
    TorrentSession(engine: ManagedEngine(offline: true))
  }
}

package enum ResumeInspection {
  /// Recover a torrent or magnet without creating a session.
  package static func source(from resume: Data) throws -> TorrentSource {
    guard let raw = qbt_copy_resume_source(resume as CFData) as Data? else {
      throw EngineError.invalidResumeData
    }
    if raw.starts(with: "magnet:?".utf8) { return .magnet(String(decoding: raw, as: UTF8.self)) }
    return .metadata(raw)
  }

  /// Decode the policy and reported piece count without opening any payload files.
  /// Only a recheck can verify the pieces on disk.
  package static func read(_ resume: Data) throws -> (policy: ResumePolicy, recordedPieces: Int) {
    var values = QBTResumePolicy()
    // The bridge writes this stack value synchronously and retains no pointer.
    guard let bytes = unsafe qbt_copy_resume_priorities(resume as CFData, &values) as Data? else {
      throw EngineError.invalidResumeData
    }
    var priorities: [Int: FilePriority] = [:]
    for (index, raw) in bytes.enumerated() {
      // Libtorrent's default value 4 maps to qBittorrent's normal priority.
      priorities[index] = FilePriority(rawValue: raw) ?? .normal
    }
    let policy = ResumePolicy(
      stopped: values.stopped, downloadLimit: values.downloadLimit, uploadLimit: values.uploadLimit,
      priorities: priorities)
    return (policy, Int(values.recordedPieces))
  }
}

// The session actor is the sole owner. Calls borrow the pointer synchronously,
// and all strings, files and alerts are copied before returning to the actor.
@safe final class ManagedEngine: RestoringEngine {
  private let offline: Bool

  init(offline: Bool = false) { self.offline = offline }

  func checkpoint(_ id: TorrentID) throws -> Data {
    guard let manager = unsafe manager,
      let resume = unsafe qbt_manager_copy_resume(manager, id.value)
    else {
      throw EngineError.nativeFailure
    }
    return resume as Data
  }

  func source(from resume: Data) throws -> TorrentSource {
    try ResumeInspection.source(from: resume)
  }

  func policy(from resume: Data) throws -> ResumePolicy {
    try ResumeInspection.read(resume).policy
  }

  func restore(_ source: TorrentSource, resume: Data, id: TorrentID, directory: URL, stopped: Bool)
    throws -> [TorrentFile]
  {
    try admit(source, resume: resume, id: id, directory: directory, stopped: stopped)
  }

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
      guard let pointer = unsafe qbt_manager_create(offline) else {
        throw EngineError.nativeFailure
      }
      unsafe manager = pointer
    }
  }

  func add(_ source: TorrentSource, id: TorrentID, directory: URL, stopped: Bool) throws
    -> [TorrentFile]
  {
    try admit(source, resume: nil, id: id, directory: directory, stopped: stopped)
  }

  private func admit(
    _ source: TorrentSource, resume: Data?, id: TorrentID, directory: URL, stopped: Bool
  ) throws -> [TorrentFile] {
    let destination = try DirectoryID(directory, allowPayload: resume != nil)
    guard !destinations.values.contains(where: destination.overlaps) else {
      throw SessionError.invalidInput
    }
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
      directory.path(percentEncoded: false) as CFString, stopped, resume as CFData?)
    switch result {
    case .success: break
    case .metadata: throw EngineError.invalidMetadata
    case .checkpoint: throw EngineError.invalidResumeData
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

  func acceptMetadata(for id: TorrentID, files: [TorrentFile]) throws {
    // Padding files are hidden from snapshots. Send only visible priorities
    // in native order, and let the bridge reinsert the padding entries.
    let priorities = Data(files.map { $0.priority.rawValue })
    guard let manager = unsafe manager,
      unsafe qbt_accept_metadata(manager, id.value, priorities as CFData)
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
    case .connectLoopback(let port):
      guard !offline else { throw SessionError.invalidInput }
      success = unsafe qbt_peer(manager, key, port)
    case .priority(let index, let priority):
      guard let file = Int32(exactly: index) else { throw SessionError.invalidInput }
      success = unsafe qbt_priority(manager, key, file, priority.rawValue)
    case .limits(let download, let upload):
      success = unsafe qbt_limits(manager, key, download, upload)
    case .trackers(let trackers):
      guard !offline || trackers.isEmpty else { throw SessionError.invalidInput }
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

// One caller-owned, private directory per transfer. Compare device and inode so
// case-insensitive spellings and trailing slashes cannot bypass exclusivity.
private struct DirectoryID {
  let device: UInt64
  let inode: UInt64
  private let components: [String]

  func overlaps(_ other: Self) -> Bool {
    (device == other.device && inode == other.inode)
      || components.starts(with: other.components) || other.components.starts(with: components)
  }

  init(_ directory: URL, allowPayload: Bool) throws {
    let path = directory.path(percentEncoded: false)
    guard directory.isFileURL, directory.host()?.isEmpty != false, path.hasPrefix("/"),
      !path.utf8.contains(0), !path.split(separator: "/").contains("..")
    else { throw SessionError.invalidInput }

    let files = FileManager.default
    // Foundation can shorten /private/tmp to /tmp even without a symlink
    // in the supplied path. Compare both spellings after standardization.
    let standardized = directory.standardizedFileURL.path(percentEncoded: false)
    let resolved = directory.resolvingSymlinksInPath().path(percentEncoded: false)
    guard resolved.split(separator: "/") == standardized.split(separator: "/") else {
      throw SessionError.invalidInput
    }
    let attributes = try files.attributesOfItem(atPath: path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
      let device = attributes[.systemNumber] as? NSNumber,
      let inode = attributes[.systemFileNumber] as? NSNumber,
      try allowPayload || files.contentsOfDirectory(atPath: path).isEmpty
    else { throw SessionError.invalidInput }
    // A restored tree may already have subdirectories. Reject either
    // nesting order, conservatively treating names as case insensitive.
    components = resolved.lowercased().split(separator: "/").map(String.init)
    self.device = device.uint64Value
    self.inode = inode.uint64Value
  }
}
