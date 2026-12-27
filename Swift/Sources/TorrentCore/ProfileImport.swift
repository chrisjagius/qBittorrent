import Foundation
import SQLite3

extension ProfileStore {
  /// Supply a closed copy, never a live profile.
  public enum ImportSource: Sendable {
    /// A copied BT_backup directory, optionally containing a queue file.
    case legacy(URL)
    /// A standalone SQLite database without a pending WAL or rollback journal.
    case sqlite(URL)
  }

  /// Publish a separate archive only when every record and the optional
  /// configuration directory have been read successfully. Returns names of
  /// unsupported fields. No imported file path grants access to payload files.
  public func importCopy(_ source: ImportSource, configuration: URL? = nil) throws -> Set<String> {
    let report = try importCopyWithReport(source, configuration: configuration)
    return report.torrentFields.union(report.settings)
  }

  // A SQLite extension column can have the same name as a skipped preference.
  // Keep their origins distinct for verification, even when their names coincide.
  package func importCopyWithReport(_ source: ImportSource, configuration: URL?) throws
    -> (torrentFields: Set<String>, settings: Set<String>)
  {
    try Task.checkCancellation()
    let queue: ImportQueue
    switch source {
    case .legacy(let folder) where folder.isFileURL: queue = try legacy(folder)
    case .sqlite(let file) where file.isFileURL: queue = try database(file)
    default: throw Failure.invalidRecord
    }
    let records = queue.entries.map(\.record)
    var profile = LibraryProfile(
      categories: Set(records.map(\.category)).subtracting([""]).sorted(),
      tags: Set(records.flatMap(\.tags)).sorted(), queue: records)
    var settings = Set<String>()
    if let configuration {
      try ProfileConfiguration.merge(copy: configuration, into: &profile, unsupported: &settings)
    }
    try publish(profile)
    return (Set(queue.entries.flatMap(\.unsupported)), settings)
  }

  private func checkFile(_ file: URL) throws {
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink == false else {
      throw Failure.invalidRecord
    }
  }

  private func read(_ file: URL) throws -> Data {
    try checkFile(file)
    return try Data(contentsOf: file)
  }

  // Qt registers only 40-digit ASCII hex filenames. Ignore sidecars before opening files.
  package static func legacyID(in filename: String, suffix: String) -> String? {
    guard filename.hasSuffix(suffix) else { return nil }
    let id = filename.dropLast(suffix.count)
    guard id.utf8.count == 40, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return String(id)
  }

  private func legacy(_ root: URL) throws -> ImportQueue {
    let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink == false else {
      throw Failure.invalidRecord
    }
    let names = try FileManager.default.contentsOfDirectory(
      atPath: root.path(percentEncoded: false))
    let files = Set(names)
    var ids = names.compactMap { Self.legacyID(in: $0, suffix: ".fastresume") }.sorted()
    var positions: [String: Int] = [:]
    for (index, id) in ids.enumerated() {
      guard positions.updateValue(index, forKey: id.lowercased()) == nil
      else { throw Failure.invalidRecord }
    }
    // Match loadQueue's swaps, including unqueued items displaced by a partial queue.
    if files.contains("queue") {
      var next = 0
      let queue = String(decoding: try read(root.appending(component: "queue")), as: UTF8.self)
      for line in queue.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        let id = line.trimmingCharacters(in: .whitespaces).lowercased()
        if id.isEmpty { break }
        guard let index = positions.removeValue(forKey: id) else { continue }
        if index != next {
          ids.swapAt(index, next)
          positions[ids[index].lowercased()] = index
        }
        next += 1
      }
    }
    var queue = ImportQueue()
    for id in ids {
      try Task.checkCancellation()
      let data = try read(root.appending(component: id + ".fastresume"))
      let name = id + ".torrent"
      let bytes = files.contains(name) ? try read(root.appending(component: name)) : Data()
      let metadata = bytes.isEmpty ? nil : bytes
      try queue.append(id: id, resume: data, metadata: metadata)
    }
    return queue
  }

  private func database(_ source: URL) throws -> ImportQueue {
    let path = source.path(percentEncoded: false)
    guard
      !["-wal", "-journal"].contains(where: { FileManager.default.fileExists(atPath: path + $0) })
    else { throw Failure.invalidRecord }
    let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let copy = directory.appending(component: "copy.db")
    try checkFile(source)
    try FileManager.default.copyItem(at: source, to: copy)
    try checkFile(copy)

    // SQLite owns the connection and statement. Copy each borrowed column before stepping.
    var handle: OpaquePointer?
    let status = unsafe sqlite3_open_v2(
      copy.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY, nil)
    defer { unsafe sqlite3_close(handle) }
    guard status == SQLITE_OK else { throw Failure.invalidRecord }
    // Reject future schemas before reading any rows. Earlier columns receive the
    // same defaults as DBResumeDataStorage::updateDB without modifying the copy.
    var version: OpaquePointer?
    let versionSQL = "SELECT value FROM meta WHERE name='version'"
    guard unsafe sqlite3_prepare_v2(handle, versionSQL, -1, &version, nil) == SQLITE_OK else {
      throw Failure.invalidRecord
    }
    defer { unsafe sqlite3_finalize(version) }
    guard unsafe sqlite3_step(version) == SQLITE_ROW,
      let raw = unsafe sqlite3_column_text(version, 0),
      let number = unsafe Int(String(cString: raw)),
      unsafe sqlite3_step(version) == SQLITE_DONE
    else { throw Failure.invalidRecord }
    guard (1...10).contains(number) else { throw Failure.unsupportedVersion }
    var statement: OpaquePointer?
    let sql = "SELECT * FROM torrents ORDER BY queue_position, rowid"
    guard unsafe sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
      throw Failure.invalidRecord
    }
    defer { unsafe sqlite3_finalize(statement) }
    var queue = ImportQueue()
    while true {
      try Task.checkCancellation()
      switch unsafe sqlite3_step(statement) {
      case SQLITE_DONE: return queue
      case SQLITE_ROW: break
      default: throw Failure.invalidRecord
      }
      var fields: [String: Data] = [:]
      for index in 0..<(unsafe sqlite3_column_count(statement))
      where unsafe sqlite3_column_type(statement, index) != SQLITE_NULL {
        guard let name = unsafe sqlite3_column_name(statement, index) else {
          throw Failure.invalidRecord
        }
        let key = unsafe String(cString: name)
        guard fields[key] == nil else { throw Failure.invalidRecord }
        if let value = unsafe sqlite3_column_blob(statement, index) {
          fields[key] = unsafe Data(
            bytes: value, count: Int(sqlite3_column_bytes(statement, index)))
        } else {
          // SQLite returns a null pointer for zero-length, non-NULL blobs.
          guard unsafe sqlite3_column_bytes(statement, index) == 0 else {
            throw Failure.invalidRecord
          }
          fields[key] = Data()
        }
      }
      let id = try ResumeReader.text(fields["torrent_id"])
      guard let resume = fields.removeValue(forKey: "libtorrent_resume_data") else {
        throw Failure.invalidRecord
      }
      let metadata = fields.removeValue(forKey: "metadata").flatMap { $0.isEmpty ? nil : $0 }
      try queue.append(id: id, resume: resume, metadata: metadata, columns: fields)
    }
  }
}
