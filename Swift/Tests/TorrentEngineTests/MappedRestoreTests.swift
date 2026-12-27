import Foundation
import ProbeSupport
import Testing
import TorrentCore

@testable import TorrentEngine

@Suite("Native file mapping validation")
struct MappedRestoreTests {
  @Test(arguments: [true, false]) func originalPathsOnly(v2: Bool) async throws {
    try await MappedRestoreHarness().run(v2: v2)
  }
}

private actor MappedRestoreHarness {
  // Native operations run on a dedicated queue owned by this actor.
  private let executor = DispatchSerialQueue(label: "TorrentEngineTests.mappedRestore")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe executor.asUnownedSerialExecutor()
  }

  func run(v2: Bool) throws {
    let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let engine = ManagedEngine(offline: true)
    defer { engine.shutdown() }
    let source: TorrentSource
    if v2 {
      let leaf = "d0:d6:lengthi1e11:pieces root32:" + String(repeating: "x", count: 32) + "ee"
      let meta =
        "d4:infod9:file treed1:a" + leaf + "1:dd1:b" + leaf
        + "ee12:meta versioni2e4:name1:r12:piece lengthi16384eee"
      source = .metadata(Data(meta.utf8))
    } else {
      source = .metadata(Fixture(pieceCount: 1).metadata)
    }
    let hashes = try engine.identify(source)
    let hash = try #require(v2 ? hashes.v2 : hashes.v1)
    let key = v2 ? "10:info-hash232:" : "9:info-hash20:"
    let prefix = Data("d11:file-format22:libtorrent resume file\(key)".utf8) + hash
    func restore(_ mapping: String) throws -> [TorrentFile] {
      let resume = prefix + Data("12:mapped_filesl\(mapping)ee".utf8)
      return try engine.restore(
        source, resume: resume, id: TorrentID(1), directory: directory, stopped: true)
    }
    let invalidMappings =
      v2 ? ["3:r/a5:r/d/b", "3:r/a12:r/.pad/16383"] : ["9:other.bin", "0:11:payload.bin"]
    for invalid in invalidMappings {
      do {
        _ = try restore(invalid)
        Issue.record("Accepted a renamed or out-of-range path")
      } catch EngineError.invalidResumeData {}
    }
    let files = try restore(v2 ? "3:r/a0:5:r/d/b" : "11:payload.bin")
    #expect(files.map(\.path) == (v2 ? ["r/a", "r/d/b"] : ["payload.bin"]))
  }
}
