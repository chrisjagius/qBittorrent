import Foundation
import ProbeSupport
import Testing
import TorrentEngine

@Suite("Local transfer", .timeLimit(.minutes(1)))
struct TransferTests {
  @Test("Resume a partial download in a fresh engine")
  func restart() async throws {
    let result = try await TransferProbe.run(in: .temporaryDirectory)
    #expect(result.savedPieces == 32)
    #expect(result.restoredPieces == result.savedPieces)
    #expect(result.verifiedBytes == 1_048_576)
  }

  @Test("A corrupt checkpoint fails before the engine writes files")
  func corruptCheckpoint() async throws {
    let directory = URL.temporaryDirectory.appending(
      component: UUID().uuidString, directoryHint: .isDirectory)
    let session = LoopbackSession()
    _ = try await session.openListener()
    await #expect(throws: EngineError.invalidResumeData) {
      try await session.add(
        metadata: Fixture().metadata, directory: directory, resume: Data("bad".utf8))
    }
    await session.shutdown()
    #expect(!FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)))
  }
}
