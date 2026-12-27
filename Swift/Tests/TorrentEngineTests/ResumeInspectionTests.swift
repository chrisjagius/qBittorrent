import Foundation
import Testing
import TorrentCore
import TorrentEngine

struct ResumeInspectionTests {
  @Test("Read policy and reported piece flags without a payload", arguments: [1, 2])
  func recordedPieces(version: Int) throws {
    // Version 1 uses a presence bit per byte and version 2 packs eight flags per byte.
    let pieces = version == 1 ? Data([1, 0, 2, 3]) : Data([0x90])
    let header =
      "d12:auto_managedi0e19:download_rate_limiti12345e11:file-format22:libtorrent resume file"
      + "12:file-versioni\(version)e13:file_priorityli6ei4ei0ee9:info-hash20:aaaaaaaaaaaaaaaaaaaa"
      + "6:pausedi1e6:pieces\(pieces.count):"
    let resume = Data(header.utf8) + pieces + Data("17:upload_rate_limiti1234ee".utf8)
    let result = try ResumeInspection.read(resume)
    #expect(result.recordedPieces == 2)
    #expect(result.policy.stopped)
    #expect(result.policy.downloadLimit == 12345)
    #expect(result.policy.uploadLimit == 1234)
    #expect(result.policy.priorities == [0: .high, 1: .normal, 2: .ignored])
  }

  @Test func invalidResume() {
    #expect(throws: EngineError.invalidResumeData) {
      try ResumeInspection.read(Data("bad".utf8))
    }
  }
}
