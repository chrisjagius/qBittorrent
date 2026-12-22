import CLibtorrent
import Foundation

/// One loopback-only engine with a single ordered event consumer.
/// Serial execution keeps blocking libtorrent calls off the cooperative pool.
public actor LoopbackSession {
  public enum Event: Sendable, Equatable {
    case listening(UInt16)
    case checked, finished, paused
  }

  private let queue = DispatchSerialQueue(label: "TorrentEngine.loopback")
  // The actor retains the queue for the entire lifetime of its executor.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }

  // Never escapes this actor. The last reference owns destruction of the C++ session.
  @safe private final class Owner {
    let pointer: QBTSessionRef
    init() throws {
      guard let pointer = unsafe qbt_create() else { throw EngineError.nativeFailure }
      unsafe self.pointer = pointer
    }
    deinit { unsafe qbt_destroy(pointer) }
  }

  private var owner: Owner?
  package private(set) var hasPendingRead = false

  public init() {}

  public func start() throws {
    guard owner == nil, !hasPendingRead else { throw EngineError.busy }
    owner = try Owner()
  }

  /// Cancels an outstanding read and waits for native threads to stop.
  public func shutdown() { owner = nil }

  /// Bounded native waits allow cancellation and shutdown without retaining callbacks.
  public func nextEvent(timeout: Duration = .seconds(15)) async throws -> Event {
    guard !hasPendingRead else { throw EngineError.busy }
    hasPendingRead = true
    defer { hasPendingRead = false }
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      try Task.checkCancellation()
      if let event = try poll() { return event }
      await Task.yield()
    }
    throw EngineError.timedOut
  }

  private func poll() throws -> Event? {
    guard let owner else { throw EngineError.closed }
    switch unsafe qbt_poll(owner.pointer) {
    case .idle: return nil
    case .checked: return .checked
    case .finished: return .finished
    case .paused: return .paused
    case .listening: return unsafe .listening(qbt_port(owner.pointer))
    default: throw EngineError.nativeFailure
    }
  }

  // All native calls are synchronous on this actor. No borrowed pointer, data
  // or string can escape the call or survive a suspension.
  package func add(metadata: Data, directory: URL, firstHalf: Bool = false, resume: Data? = nil)
    throws
  {
    guard let owner else { throw EngineError.closed }
    guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
    let result = unsafe qbt_add(
      owner.pointer, metadata as CFData, resume as CFData?,
      directory.path(percentEncoded: false) as CFString, firstHalf)
    switch result {
    case .success: return
    case .busy: throw EngineError.busy
    case .metadata: throw EngineError.invalidMetadata
    case .checkpoint: throw EngineError.invalidResumeData
    default: throw EngineError.nativeFailure
    }
  }

  package func connect(port: UInt16) throws {
    guard let owner else { throw EngineError.closed }
    guard unsafe qbt_connect(owner.pointer, port) else { throw EngineError.nativeFailure }
  }

  package func pause() throws {
    guard let owner else { throw EngineError.closed }
    guard unsafe qbt_pause(owner.pointer) else { throw EngineError.nativeFailure }
  }

  package func pieceCount() throws -> Int {
    guard let owner else { throw EngineError.closed }
    let count = unsafe qbt_piece_count(owner.pointer)
    guard count >= 0 else { throw EngineError.nativeFailure }
    return Int(count)
  }

  package func checkpoint() throws -> Data {
    guard let owner else { throw EngineError.closed }
    guard let data = unsafe qbt_copy_resume(owner.pointer) else { throw EngineError.nativeFailure }
    return data as Data
  }
}
