import Testing
import TorrentEngine

@Suite("Loopback lifecycle", .timeLimit(.minutes(1)))
struct LifecycleTests {
  @Test("Independent listeners can start concurrently and close twice")
  func shutdown() async throws {
    let sessions = (0..<4).map { _ in LoopbackSession() }
    // Keep every listener alive until all four have bound their own ports.
    // This exercises libtorrent's process-wide listener ID allocator.
    try await withThrowingTaskGroup(of: UInt16.self) { group in
      for session in sessions {
        group.addTask {
          try await session.start()
          guard case .listening(let port) = try await session.nextEvent() else {
            throw EngineError.nativeFailure
          }
          return port
        }
      }
      var ports = Set<UInt16>()
      for try await port in group {
        #expect(port > 0)
        ports.insert(port)
      }
      #expect(ports.count == sessions.count)
    }
    for session in sessions {
      await session.shutdown()
      await session.shutdown()
      await #expect(throws: EngineError.closed) { try await session.nextEvent() }
    }
  }

  @Test("An outstanding read stops on cancellation or shutdown", arguments: [true, false])
  func interruptRead(cancel: Bool) async throws {
    let session = LoopbackSession()
    try await session.start()
    _ = try await session.nextEvent()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let read = Task { try await session.read(signaling: signal) }
    defer { read.cancel() }
    for await _ in started { break }
    await #expect(throws: EngineError.busy) { try await session.nextEvent() }
    if cancel {
      read.cancel()
      await #expect(throws: CancellationError.self) { try await read.value }
    } else {
      await session.shutdown()
      await #expect(throws: EngineError.closed) { try await read.value }
    }
    await session.shutdown()
  }
}

extension LoopbackSession {
  // Signal from the same actor turn that enters nextEvent(). A competing
  // read cannot run until this one has taken the consumer slot and yielded.
  fileprivate func read(signaling signal: AsyncStream<Void>.Continuation) async throws -> Event {
    signal.yield()
    return try await nextEvent()
  }
}
