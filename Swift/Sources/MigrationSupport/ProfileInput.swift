import CryptoKit
import Foundation
import SQLite3
import TorrentCore
import TorrentEngine

/// Compare only filenames and digests in memory. None of these values belong in the report.
struct InputSnapshot: Equatable, Sendable {
  fileprivate struct Record: Equatable, Sendable {
    let resume: SHA256.Digest
    let metadata: SHA256.Digest?
    let embedded: SHA256.Digest?
  }

  fileprivate var records: [String: Record] = [:]
  fileprivate var files: [URL: SHA256.Digest] = [:]
  fileprivate var queued: [String] = []
  private var pendingAliases: [Data: Data] = [:]
  var fileCount: Int { files.count }
  var recordIDs: Set<String> { Set(records.keys) }

  /// Verify original bytes immediately after import, before a native checkpoint replaces them.
  func matches(_ profile: LibraryProfile) -> Bool {
    var remaining = records
    var aliases: [String: String] = [:]
    for item in profile.queue {
      let id = item.id.lowercased()
      guard let original = remaining.removeValue(forKey: id),
        original.resume == SHA256.hash(data: item.resume), matchesQtFields(item)
      else { return false }
      var expected = original.metadata
      // Derive the two storage keys independently with libtorrent. Account
      // for every source record even when recovery shortened the queue.
      if profile.queue.count < records.count,
        let identity = try? identity(of: item),
        let v2 = identity.v2, let v1 = identity.v1 ?? pendingAliases[v2]
      {
        let keys = InfoHashes(v1: v1, v2: v2).profileKeys
        if id == keys[0], let old = remaining.removeValue(forKey: keys[1]) {
          aliases[keys[1]] = id
          if expected == nil && original.embedded == nil {
            expected = old.metadata ?? old.embedded
          }
        }
      }
      guard expected == item.metadata.map({ SHA256.hash(data: $0) }) else { return false }
    }
    var seen = Set<String>()
    let order = queued.map { aliases[$0] ?? $0 }.filter { seen.insert($0).inserted }
    return remaining.isEmpty && profile.queue.lazy.map({ $0.id.lowercased() }).starts(with: order)
  }

  private func identity(of item: LibraryProfile.Record) throws -> TorrentIdentity {
    if let metadata = item.metadata { return try TorrentIdentity(metadata: metadata) }
    switch try ResumeInspection.source(from: item.resume) {
    case .metadata(let data): return try TorrentIdentity(metadata: data)
    case .magnet(let magnet): return try TorrentIdentity(magnet: magnet)
    }
  }

  // Compare normalized values to the raw Qt fields retained during import.
  // A second successful restore would otherwise repeat the same conversion error.
  private func matchesQtFields(_ item: LibraryProfile.Record) -> Bool {
    let fields = item.fields
    if fields["torrent_id"] != nil {
      if let stopped = fields["stopped"] {
        guard let value = Int(String(decoding: stopped, as: UTF8.self)),
          item.imported?.stopped == (value != 0)
        else { return false }
      }
      return Data(item.category.utf8) == (fields["category"] ?? Data())
        && Data(item.tags.joined(separator: ",").utf8) == (fields["tags"] ?? Data())
    }
    // Legacy categories are bencoded strings and tags are a list of strings.
    func encoded(_ value: String) -> String { "\(value.utf8.count):" + value }
    let tags = "l" + item.tags.map(encoded).joined() + "e"
    return Data(encoded(item.category).utf8) == (fields["qBt-category"] ?? Data("0:".utf8))
      && Data(tags.utf8) == (fields["qBt-tags"] ?? Data("le".utf8))
  }

  fileprivate mutating func insert(_ id: String, resume: Data, metadata: SHA256.Digest?)
    throws
  {
    // Qt uses an ASCII 40-character storage key even for v2 torrents.
    guard id.utf8.count == 40, id.allSatisfy({ $0.isASCII && $0.isHexDigit }),
      records[id.lowercased()] == nil
    else { throw ProfileInput.Failure.invalidRecordID }
    let embedded = metadata == nil ? try? ProfileStore.embeddedMetadata(in: resume) : nil
    // An older pending magnet can be the only record with both full topics.
    // Key this lookup by all 32 bytes, never just the Qt storage key.
    if metadata == nil, embedded == nil,
      case .magnet(let magnet) = try? ResumeInspection.source(from: resume),
      let identity = try? TorrentIdentity(magnet: magnet),
      let v1 = identity.v1, let v2 = identity.v2
    {
      pendingAliases[v2] = v1
    }
    records[id.lowercased()] = Record(
      resume: SHA256.hash(data: resume), metadata: metadata,
      embedded: embedded.map { SHA256.hash(data: $0) })
  }
}

/// Inspect an explicitly supplied, closed copy independently from the importer.
struct ProfileInput: Sendable {
  enum Failure: Error, Equatable {
    case unsafePath, pendingTransaction, invalidDatabase, invalidRecordID, emptyProfile,
      emptyConfiguration
  }

  let source: ProfileStore.ImportSource
  let configuration: URL?

  func snapshot() throws -> InputSnapshot {
    var result = InputSnapshot()
    switch source {
    case .legacy(let root):
      let names = try contents(root)
      for name in names
      where name == "queue" || ProfileStore.legacyID(in: name, suffix: ".torrent") != nil {
        let file = root.appending(component: name)
        result.files[file] = try digest(file)
      }
      for name in names {
        guard let id = ProfileStore.legacyID(in: name, suffix: ".fastresume") else { continue }
        let file = root.appending(component: name)
        try checkFile(file)
        let resume = try Data(contentsOf: file)
        let metadata = result.files[root.appending(component: id + ".torrent")]
        // A zero-length metadata file represents a pending magnet.
        try result.insert(
          id, resume: resume, metadata: metadata == SHA256.hash(data: Data()) ? nil : metadata)
        result.files[file] = result.records[id.lowercased()]?.resume
      }
      // Qt's queue can list only part of the library. Check each recognized
      // transfer once, without deriving an order for the unqueued remainder.
      if names.contains("queue") {
        let bytes = try Data(contentsOf: root.appending(component: "queue"))
        let queue = String(decoding: bytes, as: UTF8.self)
        var remaining = result.recordIDs
        for line in queue.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
          let id = line.trimmingCharacters(in: .whitespaces).lowercased()
          if id.isEmpty { break }
          if remaining.remove(id) != nil { result.queued.append(id) }
        }
      }
    case .sqlite(let database):
      let path = try checkedPath(database)
      guard
        !["-wal", "-journal"].contains(where: { FileManager.default.fileExists(atPath: path + $0) })
      else { throw Failure.pendingTransaction }
      result.files[database] = try digest(database)
      try readRows(path, into: &result)
    }
    guard !result.records.isEmpty else { throw Failure.emptyProfile }
    if let configuration {
      let known: Set<String> = [
        "categories.json", "qBittorrent.ini", "qBittorrent_new.ini",
        "qBittorrent.conf", "qBittorrent_new.conf",
      ]
      let names = try known.intersection(contents(configuration))
      guard !names.isEmpty else { throw Failure.emptyConfiguration }
      for name in names {
        let file = configuration.appending(component: name)
        result.files[file] = try digest(file)
      }
    }
    return result
  }

  private func checkedPath(_ url: URL) throws -> String {
    let path = url.path(percentEncoded: false)
    guard url.isFileURL, url.host()?.isEmpty != false, path.hasPrefix("/"),
      !path.utf8.contains(0), !path.split(separator: "/").contains(".."),
      url.standardizedFileURL.pathComponents == url.resolvingSymlinksInPath().pathComponents
    else { throw Failure.unsafePath }
    return path
  }

  private func contents(_ directory: URL) throws -> [String] {
    let path = try checkedPath(directory)
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
      throw Failure.unsafePath
    }
    return try FileManager.default.contentsOfDirectory(atPath: path)
  }

  private func checkFile(_ file: URL) throws {
    let attributes = try FileManager.default.attributesOfItem(
      atPath: file.path(percentEncoded: false))
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      attributes[.referenceCount] as? NSNumber == 1
    else { throw Failure.unsafePath }
  }

  private func digest(_ file: URL) throws -> SHA256.Digest {
    try checkFile(file)
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
      try Task.checkCancellation()
      hash.update(data: chunk)
    }
    return hash.finalize()
  }

  private func readRows(_ path: String, into result: inout InputSnapshot) throws {
    // Build a URI from the path to escape '?' and '#'. A closed, immutable database
    // needs neither locks nor sidecar files. No write-capable handle is opened.
    let uri = URL(filePath: path).absoluteString + "?immutable=1"
    var handle: OpaquePointer?
    let status = unsafe sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
    defer { unsafe sqlite3_close(handle) }
    guard status == SQLITE_OK else { throw Failure.invalidDatabase }
    var statement: OpaquePointer?
    let sql = "SELECT * FROM torrents ORDER BY queue_position, rowid"
    guard unsafe sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK
    else { throw Failure.invalidDatabase }
    defer { unsafe sqlite3_finalize(statement) }
    // SQLite owns the names and row buffers. Copy or hash each value before stepping.
    var columns: [String: Int32] = [:]
    for index in 0..<(unsafe sqlite3_column_count(statement)) {
      guard let name = unsafe sqlite3_column_name(statement, index) else {
        throw Failure.invalidDatabase
      }
      columns[unsafe String(cString: name)] = index
    }
    guard let key = columns["torrent_id"], let resume = columns["libtorrent_resume_data"]
    else { throw Failure.invalidDatabase }
    func blob(_ index: Int32) throws -> Data? {
      guard let value = unsafe sqlite3_column_blob(statement, index) else {
        guard unsafe sqlite3_column_bytes(statement, index) == 0 else {
          throw Failure.invalidDatabase
        }
        return nil
      }
      let count = unsafe sqlite3_column_bytes(statement, index)
      return unsafe Data(bytes: value, count: Int(count))
    }
    while true {
      try Task.checkCancellation()
      switch unsafe sqlite3_step(statement) {
      case SQLITE_DONE: return
      case SQLITE_ROW: break
      default: throw Failure.invalidDatabase
      }
      guard let raw = unsafe sqlite3_column_text(statement, key),
        unsafe sqlite3_column_bytes(statement, key) == 40
      else { throw Failure.invalidRecordID }
      let id = unsafe String(cString: raw)
      guard let bytes = try blob(resume) else { throw Failure.invalidDatabase }
      let metadata = try columns["metadata"].flatMap(blob)
      try result.insert(id, resume: bytes, metadata: metadata.map { SHA256.hash(data: $0) })
      result.queued.append(id.lowercased())
    }
  }
}
