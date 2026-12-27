import Foundation

/// Qt writes the new v2 record before removing its v1 alias. Either one
/// can appear first in the queue after an interruption.
struct ImportQueue {
  struct Entry {
    let record: LibraryProfile.Record
    let hashes: InfoHashes
    let hasEmbeddedInfo: Bool
    let unsupported: Set<String>

    init(id: String, resume: Data, metadata: Data?, columns: [String: Data]?) throws {
      var reader = ResumeReader(bytes: resume)
      var skipped = Set<String>()
      record = try reader.record(
        id: id, metadata: metadata, columns: columns, unsupported: &skipped)
      hashes = reader.hashes
      hasEmbeddedInfo = reader.hasEmbeddedInfo
      unsupported = skipped
    }

    func merging(_ other: Entry) throws -> Entry {
      let identity = InfoHashes(v1: hashes.v1 ?? other.hashes.v1, v2: hashes.v2 ?? other.hashes.v2)
      let keys = identity.profileKeys
      // A truncated v2 storage key cannot establish identity. Require both
      // full hashes to agree wherever they are available.
      guard keys.count == 2, Set(keys) == [record.id, other.record.id],
        hashes.all.allSatisfy(identity.all.contains),
        other.hashes.all.allSatisfy(identity.all.contains)
      else { throw ProfileStore.Failure.invalidRecord }
      let (current, old) = record.id == keys[0] ? (self, other) : (other, self)
      guard current.record.metadata == nil, !current.hasEmbeddedInfo,
        let metadata = try old.record.metadata
          ?? ProfileStore.embeddedMetadata(in: old.record.resume)
      else { return current }
      // Validate the fallback against the preferred resume, including all
      // mapped paths, before accepting any state from the combined record.
      let saved = current.record
      return try Entry(
        id: saved.id, resume: saved.resume, metadata: metadata,
        columns: saved.fields["torrent_id"] == nil ? nil : saved.fields)
    }
  }

  private(set) var entries: [Entry] = []
  private var positions: [String: Int] = [:]
  private var seen = Set<String>()

  mutating func append(id: String, resume: Data, metadata: Data?, columns: [String: Data]? = nil)
    throws
  {
    guard seen.insert(id.lowercased()).inserted else { throw ProfileStore.Failure.invalidRecord }
    let entry = try Entry(id: id, resume: resume, metadata: metadata, columns: columns)
    let keys = entry.hashes.profileKeys
    let matches = Set(keys.compactMap { positions[$0] })
    guard matches.count <= 1 else { throw ProfileStore.Failure.invalidRecord }
    let position = matches.first ?? entries.count
    if position == entries.count {
      entries.append(entry)
    } else {
      entries[position] = try entries[position].merging(entry)
    }
    for key in keys { positions[key] = position }
  }
}
