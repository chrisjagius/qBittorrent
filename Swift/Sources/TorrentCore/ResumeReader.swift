import CryptoKit
import Foundation

extension ProfileStore {
  /// Metadata carried only in a legacy resume has no standalone torrent file.
  /// Preserve its exact info dictionary when the preferred record needs it.
  package static func embeddedMetadata(in resume: Data) throws -> Data? {
    var reader = ResumeReader(bytes: resume)
    guard let info = try reader.dictionary()["info"] else { return nil }
    return Data("d4:info".utf8) + info + Data("e".utf8)
  }
}

/// Walk bounded bencode without re-encoding signed or hashed bytes.
struct ResumeReader {
  let bytes: Data
  private(set) var hashes = InfoHashes(v1: nil, v2: nil)
  private(set) var hasEmbeddedInfo = false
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
    let info = try validateIdentity(id: id, source: source, metadata: metadata)
    let fields = source.filter { $0.key.hasPrefix("qBt-") }
    var settings = try ImportedTorrent(source: source, columns: columns, unsupported: &unsupported)
    let mappings = try Self.list(source["mapped_files"], limit: Self.fileLimit)
    // Without a verified layout we must assume a nonempty mapping changes paths.
    if mappings.contains(where: { !$0.isEmpty }),
      (try? Self.originalPaths(mappings, info: info)) != true
    {
      settings.requiresPathMapping = true
      unsupported.insert("mapped_files")
    }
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

  private mutating func validateIdentity(id: String, source: [String: Data], metadata: Data?) throws
    -> [String: Data]?
  {
    func hash(_ key: String, length: Int) throws -> Data? {
      guard let encoded = source[key] else { return nil }
      guard encoded.first != 105, let bytes = try Self.scalar(encoded) else { throw invalid }
      guard bytes.count == length else { throw invalid }
      // libtorrent emits a zero-filled slot for the absent half of a single-version ID.
      return bytes.allSatisfy { $0 == 0 } ? nil : bytes
    }
    let v1 = try hash("info-hash", length: 20)
    let v2 = try hash("info-hash2", length: 32)
    hashes = InfoHashes(v1: v1, v2: v2)
    guard hashes.profileKeys.contains(id.lowercased()) else { throw invalid }
    let embeddedInfo = source["info"]
    hasEmbeddedInfo = embeddedInfo != nil
    var info = embeddedInfo
    if let metadata {
      var reader = ResumeReader(bytes: metadata)
      guard let detached = try reader.dictionary(allowBinaryKeys: true)["info"],
        embeddedInfo == nil || embeddedInfo == detached
      else { throw invalid }
      info = detached
    }
    guard let info else { return nil }
    guard info.first == 100 else { throw invalid }
    // Authenticate the exact bytes before using metadata to complete an older
    // single-hash resume record during a hybrid storage-key transition.
    if let v1, Data(Insecure.SHA1.hash(data: info)) != v1 { throw invalid }
    if let v2, Data(SHA256.hash(data: info)) != v2 { throw invalid }
    var reader = ResumeReader(bytes: info)
    let fields = try reader.dictionary(allowBinaryKeys: true)
    if v1 == nil || v2 == nil, fields["pieces"] != nil, fields["file tree"] != nil,
      fields["meta version"] == Data("i2e".utf8)
    {
      hashes = InfoHashes(
        v1: v1 ?? Data(Insecure.SHA1.hash(data: info)), v2: v2 ?? Data(SHA256.hash(data: info)))
    }
    return fields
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

  static func list(_ data: Data?, limit: Int = .max) throws -> [Data] {
    guard let data else { return [] }
    var reader = ResumeReader(bytes: data)
    guard reader.next == 108 else { throw reader.invalid }
    reader.offset += 1
    var values: [Data] = []
    while reader.next != 101 {
      guard values.count < limit else { throw reader.invalid }
      values.append(try data.subdata(in: reader.payload()))
    }
    return values
  }

  fileprivate mutating func dictionary(allowBinaryKeys: Bool = false) throws -> [String: Data] {
    let fields = try dictionaryValue(allowBinaryKeys: allowBinaryKeys)
    guard offset == bytes.count else { throw invalid }
    return fields
  }

  private mutating func dictionaryValue(allowBinaryKeys: Bool) throws -> [String: Data] {
    guard next == 100 else { throw invalid }
    offset += 1
    var values: [String: Data] = [:]
    while next != 101 {
      let key = String(data: bytes.subdata(in: try payload()), encoding: .utf8)
      let start = offset
      try skip(depth: 0)
      // Unknown extension keys in torrent metadata can be binary. Preserve
      // their original bytes without interpreting them as profile settings.
      guard let key else {
        guard allowBinaryKeys else { throw invalid }
        continue
      }
      guard values[key] == nil else { throw invalid }
      values[key] = bytes.subdata(in: start..<offset)
    }
    offset += 1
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

extension ResumeReader {
  // Match the bridge's layout limit before allocating a list of path strings.
  fileprivate static let fileLimit = 100_000

  fileprivate static func safeComponent(_ bytes: Data) -> Bool {
    guard let name = String(data: bytes, encoding: .utf8) else { return false }
    return !name.isEmpty && name != "." && name != ".."
      && !bytes.contains(0) && !bytes.contains(47) && !bytes.contains(92)
  }

  // Compare path bytes, including the torrent root for multi-file layouts.
  // Swift String equality would also accept canonically equivalent spellings.
  fileprivate static func originalPaths(_ mappings: [Data], info fields: [String: Data]?) throws
    -> Bool
  {
    guard let fields, let name = fields["name.utf-8"] ?? fields["name"], name.first != 105,
      let root = try scalar(name), safeComponent(root)
    else { return false }

    let invalid = ProfileStore.Failure.invalidRecord
    var index = 0
    func check(_ file: [String: Data], path: [Data], pieceLength: Int? = nil) throws {
      guard index < fileLimit, file["length"]?.first == 105, file["attr"]?.first != 105,
        let length = Int(try text(scalar(file["length"]))), length >= 0
      else { throw invalid }
      if pieceLength != nil, length > 0 {
        guard file["pieces root"]?.first != 105, try scalar(file["pieces root"])?.count == 32
        else { throw invalid }
      }
      let attributes = try scalar(file["attr"]) ?? Data()
      guard !attributes.contains(UInt8(ascii: "l")) else { throw invalid }
      if index < mappings.count, !mappings[index].isEmpty {
        let mapping = mappings[index]
        guard !attributes.contains(UInt8(ascii: "p")),
          mapping.range(of: Data("_____padding_file_".utf8)) == nil,
          mapping.elementsEqual(path.joined(separator: [UInt8(ascii: "/")]))
        else { throw invalid }
      }
      index += 1
      // V1 lists padding explicitly. V2 inserts it to align the next file.
      if let pieceLength, !length.isMultiple(of: pieceLength) {
        guard index >= mappings.count || mappings[index].isEmpty else { throw invalid }
        index += 1
      }
    }

    if let tree = fields["file tree"] {
      guard fields["meta version"] == Data("i2e".utf8), fields["piece length"]?.first == 105,
        let size = Int(try text(scalar(fields["piece length"]))), size >= 16_384,
        size.nonzeroBitCount == 1
      else { return false }
      var entries = ResumeReader(bytes: tree)
      try entries.walkTree(path: [root], singleFile: fields["files"] == nil) { file, path in
        try check(file, path: path, pieceLength: size)
      }
    } else if let files = fields["files"] {
      var entries = ResumeReader(bytes: files)
      guard entries.next == 108 else { return false }
      entries.offset += 1
      while entries.next != 101 {
        let file = try entries.dictionaryValue(allowBinaryKeys: true)
        let path = try list(file["path.utf-8"] ?? file["path"], limit: 100)
        guard !path.isEmpty, path.allSatisfy(safeComponent) else { return false }
        try check(file, path: [root] + path)
      }
    } else {
      try check(fields, path: [root])
    }
    return mappings.dropFirst(index).allSatisfy(\.isEmpty)
  }

  // Preserve the encoded order of v2 file indices. The initial dictionary scan
  // has already bounded nesting, and this walk never copies a whole subtree.
  fileprivate mutating func walkTree(
    path: [Data], singleFile: Bool, visit: ([String: Data], [Data]) throws -> Void
  ) throws {
    guard next == 100 else { throw invalid }
    offset += 1
    var previous: Data?
    while next != 101 {
      let component = bytes.subdata(in: try payload())
      guard Self.safeComponent(component), previous?.lexicographicallyPrecedes(component) != false,
        next == 100
      else { throw invalid }
      if bytes[offset...].starts(with: "d0:".utf8) {
        offset += 3
        let file = try dictionaryValue(allowBinaryKeys: true)
        guard next == 101 else { throw invalid }
        offset += 1
        let single = singleFile && previous == nil && next == 101
        try visit(file, single ? [component] : path + [component])
      } else {
        try walkTree(path: path + [component], singleFile: false, visit: visit)
      }
      previous = component
    }
    offset += 1
  }
}
