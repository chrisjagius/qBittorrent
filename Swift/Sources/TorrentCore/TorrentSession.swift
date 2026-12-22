import Foundation

/// Serializes policy decisions and engine calls on a dedicated dispatch queue.
public actor TorrentSession {
  private let queue = DispatchSerialQueue(label: "TorrentCore.session")
  // The queue is immutable and retained for the lifetime of this actor.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }

  private let engine: any SessionEngine
  private var owners: [Data: TorrentID] = [:]
  private var records: [TorrentID: TorrentSnapshot] = [:]
  private var order: [TorrentID] = []
  private var nextID: UInt64 = 1
  private var pending: ArraySlice<SessionEvent> = []
  private var closed = false
  private(set) var reading = false

  package init(engine: sending any SessionEngine) { self.engine = engine }

  /// Returns a consistent view in queue order.
  public var snapshot: SessionSnapshot {
    let torrents = order.compactMap { records[$0] }
    return SessionSnapshot(
      torrents: torrents.filter { $0.state != .finished }
        + torrents.filter { $0.state == .finished })
  }

  /// Adds one transfer. A duplicate leaves the existing transfer unchanged.
  /// Supply an empty, private directory and keep exclusive access until removal or shutdown.
  @discardableResult
  public func add(_ source: TorrentSource, to directory: URL, stopped: Bool = false) throws
    -> TorrentID
  {
    try checkOpen()
    let hashes = try engine.identify(source)
    if let existing = hashes.all.compactMap({ owners[$0] }).first {
      throw SessionError.duplicate(existing)
    }
    let id = TorrentID(nextID)
    nextID += 1
    let files = try engine.add(source, id: id, directory: directory, stopped: stopped)
    records[id] = TorrentSnapshot(
      id: id, hashes: hashes, isStopped: stopped,
      state: files.isEmpty ? .fetchingMetadata : .checking, files: files)
    order.append(id)
    for hash in hashes.all { owners[hash] = id }
    return id
  }

  /// Commits state only after the engine accepts the command.
  public func perform(_ command: TorrentCommand, on id: TorrentID) throws {
    try checkOpen()
    guard var torrent = records[id] else { throw SessionError.unknownTorrent }
    switch command {
    case .stop, .start:
      let stopped = command == .stop
      guard torrent.isStopped != stopped || torrent.state == .failed else { return }
      if !stopped, torrent.state == .failed {
        // An unverified magnet must be removed and added again.
        guard !torrent.files.isEmpty else { throw SessionError.invalidInput }
        torrent.state = .downloading
      }
      torrent.isStopped = stopped
    case .recheck:
      guard !torrent.files.isEmpty else { throw SessionError.invalidInput }
      torrent.state = .checking
    case .connectLoopback(let port):
      guard port > 0, !torrent.isStopped else { throw SessionError.invalidInput }
    case .priority(let file, let priority):
      guard let index = torrent.files.firstIndex(where: { $0.index == file }) else {
        throw SessionError.invalidInput
      }
      if torrent.state == .finished, torrent.files[index].priority == .ignored, priority != .ignored
      {
        torrent.state = .downloading
      }
      torrent.files[index].priority = priority
    case .limits(let download, let upload):
      guard download >= 0, upload >= 0 else { throw SessionError.invalidInput }
      torrent.downloadLimit = download
      torrent.uploadLimit = upload
    case .trackers(let trackers):
      guard Set(trackers).count == trackers.count else { throw SessionError.invalidInput }
      torrent.trackers = trackers
    case .remove:
      try engine.perform(command, on: id)
      records[id] = nil
      order.removeAll { $0 == id }
      for hash in torrent.hashes.all { owners[hash] = nil }
      return
    }
    try engine.perform(command, on: id)
    records[id] = torrent
  }

  /// Moves selected downloads in their existing order. Completed items have no queue position.
  public func move(_ ids: Set<TorrentID>, _ direction: QueueMove) throws {
    try checkOpen()
    guard ids.allSatisfy({ records[$0] != nil }) else { throw SessionError.unknownTorrent }
    let downloads = order.filter { records[$0]?.state != .finished }
    var selected = downloads.filter(ids.contains)
    guard !selected.isEmpty else { return }
    let moved = downloads.moving(ids, direction)
    if direction == .down || direction == .top { selected.reverse() }
    try engine.move(selected, direction)
    order = moved + order.filter { records[$0]?.state == .finished }
  }
}

extension Array where Element == TorrentID {
  fileprivate func moving(_ ids: Set<TorrentID>, _ direction: QueueMove) -> Self {
    switch direction {
    case .top: return filter(ids.contains) + filter { !ids.contains($0) }
    case .bottom: return filter { !ids.contains($0) } + filter(ids.contains)
    case .up, .down:
      var result = self
      let step = direction == .up ? -1 : 1
      for offset in indices {
        let index = direction == .up ? offset : count - 1 - offset
        let other = index + step
        if ids.contains(self[index]), indices.contains(other) {
          result.swapAt(index, other)
        }
      }
      return result
    }
  }
}

extension TorrentSession {
  private func checkOpen() throws {
    guard !closed else { throw SessionError.closed }
    try Task.checkCancellation()
  }

  /// Ends this session permanently. Any active read throws on its next turn.
  public func shutdown() {
    guard !closed else { return }
    closed = true
    pending = []
    engine.shutdown()
  }

  /// Drive this from one consumer. Only one batch is buffered, and state
  /// advances as each event is delivered. Cancellation leaves unread events intact.
  public func nextEvent() async throws -> SessionEvent {
    guard !reading else { throw SessionError.busy }
    reading = true
    defer { reading = false }
    while true {
      try checkOpen()
      if pending.isEmpty {
        pending = try engine.poll().coalesced()[...]
      }
      while let event = pending.popFirst() {
        if let accepted = try apply(event) { return accepted }
      }
      await Task.yield()
    }
  }

  private func apply(_ event: SessionEvent) throws -> SessionEvent? {
    guard let id = event.id else { return event }
    guard var torrent = records[id] else { return nil }
    switch event {
    case .sessionFailure: return event
    case .metadata(_, let hashes, let files):
      guard torrent.hashes.all.allSatisfy(hashes.all.contains),
        hashes.all.allSatisfy({ owners[$0] == nil || owners[$0] == id }),
        !files.isEmpty
      else {
        try perform(.stop, on: id)
        records[id]?.state = .failed
        return .failed(id)
      }
      try engine.acceptMetadata(for: id)
      for hash in hashes.all { owners[hash] = id }
      torrent.hashes = hashes
      torrent.files = files
      torrent.state = .checking
    case .checked:
      if torrent.state == .checking { torrent.state = .downloading }
    case .progress(_, let bytes):
      if torrent.state != .finished { torrent.completedBytes = bytes }
    case .finished:
      torrent.state = .finished
      torrent.completedBytes = torrent.files.reduce(0) {
        $0 + ($1.priority == .ignored ? 0 : $1.size)
      }
    case .failed:
      torrent.state = .failed
    }
    records[id] = torrent
    return event
  }
}
