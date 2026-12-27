import Foundation

/// Serializes policy decisions and engine calls on a dedicated dispatch queue.
public actor TorrentSession {
  private let executor = SessionExecutor()
  // The actor owns the same executor for its entire lifetime.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe executor.asUnownedSerialExecutor()
  }

  private let engine: any SessionEngine
  private var owners: [Data: TorrentID] = [:]
  private var records: [TorrentID: TorrentSnapshot] = [:]
  private var order: [TorrentID] = []
  private var nextID: UInt64 = 1
  private var pending: ArraySlice<SessionEvent> = []
  private var closed = false
  private var reading = false
  // Native removal can finish asynchronously. Retain any outstanding grants until shutdown.
  private var grants: [TorrentID: DirectoryGrant] = [:]
  private var library = LibraryProfile()
  private var restored: [TorrentID: LibraryProfile.Record] = [:]
  private var originals: [TorrentID: Data] = [:]

  package init(engine: sending any SessionEngine) { self.engine = engine }

  /// Imported preferences retained for future checkpoints. They never enable session behavior.
  package var archivedSettings: [String: String] { library.settings }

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
    if case .metadata(let metadata) = source { originals[id] = metadata }
    records[id] = TorrentSnapshot(
      id: id, hashes: hashes, isStopped: stopped,
      state: files.isEmpty ? .fetchingMetadata : .checking, files: files)
    order.append(id)
    for hash in hashes.all { owners[hash] = id }
    return id
  }

  /// Add a transfer in an empty private directory selected by an app-scoped bookmark.
  /// The grant is saved with checkpoints and released after native shutdown.
  @discardableResult
  public func add(_ source: TorrentSource, bookmark: Data, stopped: Bool = false) throws
    -> TorrentID
  {
    try checkOpen()
    let grant = try DirectoryGrant(bookmark: bookmark)
    let id = try add(source, to: grant.directory, stopped: stopped)
    grants[id] = grant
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
      originals[id] = nil
      restored[id] = nil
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
    grants.removeAll()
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
      let selected = applyingSelection(to: files, policy: restored[id]?.policy)
      try engine.acceptMetadata(for: id, files: selected)
      for hash in hashes.all { owners[hash] = id }
      torrent.hashes = hashes
      torrent.files = selected
      torrent.state = .checking
      records[id] = torrent
      return .metadata(id, hashes, selected)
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

extension TorrentSession {
  // Apply by native index in one pass. A magnet keeps its selection until
  // its visible layout is known, even across intervening checkpoints.
  private func applyingSelection(to layout: [TorrentFile], policy: ResumePolicy?) -> [TorrentFile] {
    guard let policy, !policy.priorities.isEmpty else { return layout }
    // Qt treats a nonempty selection as exhaustive, even if metadata reveals more files.
    return layout.map { file in
      var selected = file
      selected.priority = policy.priorities[file.index] ?? .ignored
      return selected
    }
  }

  /// Capture one queue revision without interleaving commands or event application.
  package func checkpoint() throws -> LibraryProfile {
    try checkOpen()
    guard let engine = engine as? any RestoringEngine else { throw SessionError.invalidInput }
    var profile = library
    var seen = Set<String>()
    for torrent in snapshot.torrents {
      try Task.checkCancellation()
      let id = torrent.id
      let resume = try engine.checkpoint(id)
      guard !resume.isEmpty, let key = torrent.hashes.profileKeys.first else {
        throw SessionError.invalidInput
      }
      var record =
        restored[id] ?? LibraryProfile.Record(id: key, metadata: originals[id], resume: resume)
      guard seen.insert(record.id.lowercased()).inserted else { throw SessionError.invalidInput }
      if record.imported != nil && record.originalResume == nil {
        record.originalResume = record.resume
      }
      record.bookmark = grants[id]?.bookmark
      record.resume = resume
      var policy = ResumePolicy(torrent)
      if torrent.files.isEmpty, let pending = record.policy {
        policy.priorities = pending.priorities
      }
      record.policy = policy
      profile.queue.append(record)
    }
    return profile
  }

  /// Admit the whole queue paused. A failed native operation retires this
  /// fresh session, so no partially restored queue can be observed or saved.
  package func restore(
    _ profile: LibraryProfile, directories: [String: URL], useSavedBookmarks: Bool = false
  ) throws {
    try checkOpen()
    guard nextID == 1, !reading, let engine = engine as? any RestoringEngine else {
      throw SessionError.busy
    }
    var hashes = Set<Data>()
    var keys = Set<String>()
    let plans = try profile.queue.map { record in
      try Task.checkCancellation()
      guard keys.insert(record.id.lowercased()).inserted,
        record.imported?.requiresPathMapping != true
      else { throw SessionError.invalidInput }
      let plan = try RestorePlan(
        record: record, directory: directories[record.id], useSavedBookmarks: useSavedBookmarks,
        engine: engine)
      guard hashes.isDisjoint(with: plan.hashes.all) else { throw SessionError.invalidInput }
      hashes.formUnion(plan.hashes.all)
      return plan
    }
    do {
      var start: [TorrentID] = []
      for plan in plans {
        try Task.checkCancellation()
        let id = TorrentID(nextID)
        nextID += 1
        let layout = try engine.restore(
          plan.source, resume: plan.record.resume, id: id, directory: plan.directory, stopped: true)
        let policy = plan.policy
        let files = applyingSelection(to: layout, policy: policy)
        if files != layout { try engine.acceptMetadata(for: id, files: files) }
        records[id] = TorrentSnapshot(
          id: id, hashes: plan.hashes, isStopped: true,
          state: files.isEmpty ? .fetchingMetadata : .checking, files: files,
          name: plan.record.imported?.name ?? "", comment: plan.record.imported?.comment ?? "",
          category: plan.record.category, tags: plan.record.tags)
        order.append(id)
        restored[id] = plan.record
        restored[id]?.policy = policy
        grants[id] = plan.grant
        for hash in plan.hashes.all { owners[hash] = id }
        if policy.downloadLimit != 0 || policy.uploadLimit != 0 {
          try perform(.limits(download: policy.downloadLimit, upload: policy.uploadLimit), on: id)
        }
        if !plan.trackers.isEmpty { try perform(.trackers(plan.trackers), on: id) }
        if !policy.stopped { start.append(id) }
      }
      for id in start { try perform(.start, on: id) }
      try Task.checkCancellation()
      library = profile
      library.queue = []
    } catch {
      shutdown()
      restored.removeAll()
      records.removeAll()
      owners.removeAll()
      order.removeAll()
      throw error
    }
  }
}
