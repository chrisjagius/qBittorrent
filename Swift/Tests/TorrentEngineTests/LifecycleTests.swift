import Testing
import TorrentEngine

@Suite("Loopback lifecycle", .timeLimit(.minutes(1)))
struct LifecycleTests {
  @Test("Closing a session twice is safe", arguments: 0..<4)
  func shutdown(_ iteration: Int) async throws {
    let session = LoopbackSession()
    try await session.start()
    guard case .listening(let port) = try await session.nextEvent() else {
      Issue.record("Missing loopback listener")
      return
    }
    #expect(port > 0)
    await session.shutdown()
    await session.shutdown()
    await #expect(throws: EngineError.closed) { try await session.nextEvent() }
  }

  @Test("An outstanding read stops on cancellation or shutdown", arguments: [true, false])
  func interruptRead(cancel: Bool) async throws {
    let session = LoopbackSession()
    try await session.start()
    _ = try await session.nextEvent()
    let read = Task { try await session.nextEvent() }
    // Wait for the read to acquire the consumer slot before interrupting it.
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await session.hasPendingRead), ContinuousClock.now < deadline {
      await Task.yield()
    }
    try #require(await session.hasPendingRead)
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
