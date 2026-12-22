import CryptoKit
import Foundation
import Testing
import TorrentEngine

@Suite("Offline identity")
struct IdentityTests {
  enum Version: CaseIterable, Sendable { case v1, v2, hybrid }

  @Test("File and magnet keep every full hash", arguments: Version.allCases)
  func identity(_ version: Version) throws {
    let byte = Data([42])
    var info = Data("d".utf8)
    if version != .v1 {
      info += Data("9:file treed1:xd0:d6:lengthi1e11:pieces root32:".utf8)
      info += Data(SHA256.hash(data: byte))
      info += Data("eee".utf8)
    }
    if version != .v2 { info += Data("6:lengthi1e".utf8) }
    if version != .v1 { info += Data("12:meta versioni2e".utf8) }
    info += Data("4:name1:x12:piece lengthi16384e".utf8)
    if version != .v2 {
      info += Data("6:pieces20:".utf8)
      info += Data(Insecure.SHA1.hash(data: byte))
    }
    info.append(0x65)

    let v1 = version == .v2 ? nil : Data(Insecure.SHA1.hash(data: info))
    let v2 = version == .v1 ? nil : Data(SHA256.hash(data: info))
    let metadata = Data("d4:info".utf8) + info + Data("e".utf8)
    let file = try TorrentIdentity(metadata: metadata)
    #expect(file.v1 == v1)
    #expect(file.v2 == v2)

    func hex(_ data: Data) -> String {
      data.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
    let topics = [v1.map { "xt=urn:btih:" + hex($0) }, v2.map { "xt=urn:btmh:1220" + hex($0) }]
    let magnet = "magnet:?" + topics.compactMap { $0 }.joined(separator: "&")
    #expect(try TorrentIdentity(magnet: magnet) == file)
  }

  @Test("Reject malformed input", arguments: ["", "bad", "magnet:?xt=urn:btih:x", "d4:infodee"])
  func invalid(_ input: String) {
    #expect(throws: EngineError.invalidMagnet) { try TorrentIdentity(magnet: input) }
    #expect(throws: EngineError.invalidMetadata) { try TorrentIdentity(metadata: Data(input.utf8)) }
  }
}
