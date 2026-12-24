import CryptoKit
import Foundation

/// Walk bounded bencode without re-encoding signed or hashed bytes.
struct ResumeReader {
  let bytes: Data
  private var offset = 0
  private var invalid: ProfileStore.Failure { .invalidRecord }
  private var next: UInt8? { offset < bytes.count ? bytes[offset] : nil }

  init(bytes: Data) {
    self.bytes = Data(bytes)
  }

  mutating func record(
    id: String, metadata: Data?, columns: [String: Data]? = nil,
    unsupported: inout Set<String>
  ) throws -> LibraryProfile.Record {
    let source = try dictionary()
    guard source["qBt-sslPrivateKey"] == nil, columns?["ssl_private_key"]?.isEmpty != false
    else { throw invalid }
    try validateIdentity(id: id, source: source, metadata: metadata)
    let fields = source.filter { $0.key.hasPrefix("qBt-") }
    let settings = try ImportedTorrent(source: source, columns: columns, unsupported: &unsupported)
    let category: String
    let tags: [String]
    if let columns {
      category = try Self.text(columns["category"])
      tags = try Self.text(columns["tags"]).split(separator: ",").map(String.init)
    } else {
      category = try Self.text(Self.scalar(source["qBt-category"]))
      tags = try Self.list(source["qBt-tags"]).map { try Self.text($0) }
    }
    return LibraryProfile.Record(
      id: id.lowercased(), metadata: metadata, resume: bytes, category: category,
      tags: tags, fields: columns ?? fields, imported: settings)
  }

  private func validateIdentity(id: String, source: [String: Data], metadata: Data?) throws {
    func hash(_ key: String, length: Int) throws -> Data? {
      guard let encoded = source[key] else { return nil }
      guard encoded.first != 105, let bytes = try Self.scalar(encoded) else { throw invalid }
      guard bytes.count == length else { throw invalid }
      // libtorrent emits a zero-filled slot for the absent half of a single-version ID.
      return bytes.allSatisfy { $0 == 0 } ? nil : bytes
    }
    let v1 = try hash("info-hash", length: 20)
    let v2 = try hash("info-hash2", length: 32)
    guard InfoHashes(v1: v1, v2: v2).profileKeys.contains(id.lowercased()) else { throw invalid }
    func verify(_ info: Data) throws {
      guard info.first == 100 else { throw invalid }
      // v1 and v2 identify the exact bencoded info dictionary using SHA-1 and SHA-256.
      if let v1, Data(Insecure.SHA1.hash(data: info)) != v1 { throw invalid }
      if let v2, Data(SHA256.hash(data: info)) != v2 { throw invalid }
    }
    if let info = source["info"] { try verify(info) }
    if let metadata {
      var reader = ResumeReader(bytes: metadata)
      guard let info = try reader.dictionary()["info"] else { throw invalid }
      try verify(info)
    }
  }

  static func text(_ value: Data?) throws -> String {
    guard let value else { return "" }
    guard let string = String(data: value, encoding: .utf8) else {
      throw ProfileStore.Failure.invalidRecord
    }
    return string
  }

  /// Returns a byte string or, for integers, its decimal digits without the delimiters.
  /// The outer dictionary scan has already checked the complete value.
  static func scalar(_ data: Data?) throws -> Data? {
    guard let data else { return nil }
    if data.first == 105 { return Data(data.dropFirst().dropLast()) }
    var reader = ResumeReader(bytes: data)
    return try data.subdata(in: reader.payload())
  }

  static func list(_ data: Data?) throws -> [Data] {
    guard let data else { return [] }
    var reader = ResumeReader(bytes: data)
    guard reader.next == 108 else { throw reader.invalid }
    reader.offset += 1
    var values: [Data] = []
    while reader.next != 101 { values.append(try data.subdata(in: reader.payload())) }
    return values
  }

  private mutating func dictionary() throws -> [String: Data] {
    guard next == 100 else { throw invalid }
    offset += 1
    var values: [String: Data] = [:]
    while next != 101 {
      let key = try Self.text(bytes.subdata(in: payload()))
      guard values[key] == nil else { throw invalid }
      let start = offset
      try skip(depth: 0)
      values[key] = bytes.subdata(in: start..<offset)
    }
    guard offset == bytes.count - 1 else { throw invalid }
    return values
  }

  private mutating func digits() throws -> Range<Int> {
    let start = offset
    while let byte = next, (48...57).contains(byte) { offset += 1 }
    guard offset > start, offset - start <= 19, offset - start == 1 || bytes[start] != 48 else {
      throw invalid
    }
    return start..<offset
  }

  private mutating func payload() throws -> Range<Int> {
    let range = try digits()
    guard next == 58, let count = Int(String(decoding: bytes[range], as: UTF8.self)),
      count <= bytes.count - offset - 1
    else { throw invalid }
    offset += 1
    defer { offset += count }
    return offset..<(offset + count)
  }

  private mutating func skip(depth: Int) throws {
    guard depth < 64, let token = next else { throw invalid }
    switch token {
    case 100, 108:
      offset += 1
      while next != 101 {
        if token == 100 { _ = try payload() }
        try skip(depth: depth + 1)
      }
      offset += 1
    case 105:
      offset += 1
      let start = offset
      if next == 45 {
        offset += 1
        guard next != 48 else { throw invalid }
      }
      _ = try digits()
      guard next == 101, Int64(String(decoding: bytes[start..<offset], as: UTF8.self)) != nil else {
        throw invalid
      }
      offset += 1
    default: _ = try payload()
    }
  }
}
