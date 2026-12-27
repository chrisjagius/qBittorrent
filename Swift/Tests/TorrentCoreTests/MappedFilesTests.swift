import CryptoKit
import Foundation
import Testing

@testable import TorrentCore

struct MappedFilesTests {
  private func check(
    _ info: String, _ names: [String], needsMapping: Bool, embedded: Bool = false,
    sqlite: Bool = false, v2: Bool = false
  ) throws {
    let bytes = Data(info.utf8)
    let hash = v2 ? Data(SHA256.hash(data: bytes)) : Data(Insecure.SHA1.hash(data: bytes))
    let id = hash.prefix(20).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    let files = names.map { "\($0.utf8.count):\($0)" }.joined()
    let key = v2 ? "10:info-hash232:" : "9:info-hash20:"
    let resume =
      Data(("d" + (embedded ? "4:info" + info : "") + key).utf8) + hash
      + Data("12:mapped_filesl\(files)ee".utf8)
    var reader = ResumeReader(bytes: resume)
    var unsupported = Set<String>()
    let record = try reader.record(
      id: id, metadata: embedded ? nil : Data("d4:info\(info)e".utf8),
      columns: sqlite ? [:] : nil, unsupported: &unsupported)
    #expect(record.imported?.requiresPathMapping == needsMapping)
    #expect(unsupported.contains("mapped_files") == needsMapping)
    #expect(record.resume == resume)
  }

  @Test(arguments: [true, false], [true, false])
  func identityAndRename(embedded: Bool, sqlite: Bool) throws {
    let info =
      "d6:lengthi1e4:name11:payload.bin12:piece lengthi16384e6:pieces20:12345678901234567890e"
    try check(info, ["payload.bin"], needsMapping: false, embedded: embedded, sqlite: sqlite)
    try check(info, ["renamed.bin"], needsMapping: true, embedded: embedded, sqlite: sqlite)
    try check(info, ["", "payload.bin"], needsMapping: true)
  }

  @Test func exactBytesAndSafeComponents() throws {
    let suffix = "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let info = "d6:lengthi1e4:name2:é" + suffix
    try check(info, ["é"], needsMapping: false)
    try check(info, ["e\u{301}"], needsMapping: true)
    for invalid in [".", "..", "../a", "/a", "a\\b", "a\0b"] {
      let unsafeInfo = "d6:lengthi1e4:name\(invalid.utf8.count):\(invalid)" + suffix
      try check(unsafeInfo, [invalid], needsMapping: true)
    }
    try check("d4:attr1:l6:lengthi1e4:name1:x" + suffix, ["x"], needsMapping: true)
  }

  @Test func malformedLayoutCannotEstablishIdentity() throws {
    let suffix = "4:name1:x12:piece lengthi16384e6:pieces20:12345678901234567890e"
    for fields in ["4:attri1e6:lengthi1e", "6:lengthi-1e", "5:filesli1ee", "6:length1:1"] {
      try check("d" + fields + suffix, ["x"], needsMapping: true)
    }
    let tree = "d9:file treed1:xd0:d6:lengthi1eeee12:meta versioni2e"
    try check(tree + "4:name1:x12:piece lengthi16384ee", ["x"], needsMapping: true, v2: true)
    try check(tree + "4:name1:x12:piece lengthi0ee", ["x"], needsMapping: true, v2: true)
  }

  @Test func unknownBinaryMetadataKeysDoNotInvalidateV1() throws {
    let info =
      Data("d6:lengthi1e4:name1:x12:piece lengthi16384e6:pieces20:123456789012345678901:".utf8)
      + Data([255]) + Data("i1ee".utf8)
    let hash = Data(Insecure.SHA1.hash(data: info))
    let id = try #require(InfoHashes(v1: hash, v2: nil).profileKeys.first)
    let resume =
      Data("d4:info".utf8) + info + Data("9:info-hash20:".utf8) + hash
      + Data("12:mapped_filesl1:xee".utf8)
    var reader = ResumeReader(bytes: resume)
    var unsupported = Set<String>()
    let record = try reader.record(id: id, metadata: nil, unsupported: &unsupported)
    #expect(record.imported?.requiresPathMapping == false)
    #expect(record.resume == resume)
    #expect(unsupported.isEmpty)
  }

  @Test func v1MultiFilePreservesExplicitPadding() throws {
    let info =
      "d5:filesld6:lengthi1e4:pathl1:aee"
      + "d4:attr1:p6:lengthi16383e4:pathl4:.pad5:16383ee"
      + "d6:lengthi1e4:pathl1:d1:beee4:name1:r12:piece lengthi16384e6:pieces40:"
      + String(repeating: "x", count: 40) + "e"
    try check(info, ["r/a", "", "r/d/b"], needsMapping: false)
    try check(info, ["", "", "r/d/b"], needsMapping: false)
    try check(info, ["r/a"], needsMapping: false)
    try check(info, ["", "r/d/b"], needsMapping: true)
    try check(info, ["", "r/.pad/16383"], needsMapping: true)
    try check(info, ["r/a", "", "d/b"], needsMapping: true)
  }

  @Test func v2TreePreservesImplicitPadding() throws {
    let leaf = "d0:d6:lengthi1e11:pieces root32:" + String(repeating: "x", count: 32) + "ee"
    let suffix = "e12:meta versioni2e4:name1:r12:piece lengthi16384ee"
    let single = "d9:file treed1:a" + leaf + suffix
    try check(single, ["a"], needsMapping: false, v2: true)
    try check(single, ["r"], needsMapping: true, v2: true)
    let multiple = "d9:file treed1:a" + leaf + "1:dd1:b" + leaf + "e" + suffix
    try check(multiple, ["r/a", "", "r/d/b"], needsMapping: false, v2: true)
    try check(multiple, ["r/a", "r/d/b"], needsMapping: true, v2: true)
    try check(multiple, ["r/a", "", "renamed"], needsMapping: true, v2: true)
  }
}
