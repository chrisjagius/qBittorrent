import CryptoKit
import Foundation
import Testing

@testable import MigrationSupport
@testable import TorrentCore

@Suite("Interrupted hybrid storage key migration")
struct HybridImportTests {
  @Test(
    "Keep the first queue slot and prefer the v2 record", arguments: [false, true], [false, true])
  func aliases(sqlite: Bool, oldFirst: Bool) async throws {
    try await HybridFixture().check(sqlite: sqlite, oldFirst: oldFirst)
  }

  @Test("Never consolidate a conflicting full identity", arguments: [false, true])
  func conflict(sqlite: Bool) async throws {
    try await HybridFixture().check(sqlite: sqlite, oldFirst: true, conflict: true)
  }

  @Test(
    "Recover embedded metadata or a pending hybrid", arguments: [false, true],
    [HybridLayout.oldEmbedded, .currentEmbedded, .pending, .v2Only, .pendingV2Only])
  func recovery(sqlite: Bool, layout: HybridLayout) async throws {
    try await HybridFixture().check(sqlite: sqlite, oldFirst: true, layout: layout)
  }
}

enum HybridLayout: Sendable {
  case detached, oldEmbedded, currentEmbedded, pending, v2Only, pendingV2Only
}

private actor HybridFixture {
  private let queue = DispatchSerialQueue(label: "MigrationSupportTests.hybrid")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    // The actor retains its queue through all database and file operations.
    unsafe queue.asUnownedSerialExecutor()
  }

  private func hex(_ bytes: Data) -> String {
    bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
  }

  func check(sqlite: Bool, oldFirst: Bool, conflict: Bool = false, layout: HybridLayout = .detached)
    async throws
  {
    let files = FileManager.default
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }

    let byte = Data([42])
    var info = Data("d9:file treed1:xd0:d6:lengthi1e11:pieces root32:".utf8)
    info += Data(SHA256.hash(data: byte))
    info += Data("eee6:lengthi1e12:meta versioni2e4:name1:x12:piece lengthi16384e6:pieces20:".utf8)
    info += Data(Insecure.SHA1.hash(data: byte)) + Data("e".utf8)
    let metadata = Data("d4:info".utf8) + info + Data("e".utf8)
    let v1 = Data(Insecure.SHA1.hash(data: info))
    var v2 = Data(SHA256.hash(data: info))
    // A matching 20-byte storage key alone is insufficient.
    if conflict { v2[31] ^= 1 }
    let old = hex(v1)
    let current = hex(v2.prefix(20))
    let other = String(repeating: "61", count: 20)
    let ids = oldFirst ? [old, other, current] : [current, other, old]
    let pending = layout == .pending || layout == .pendingV2Only
    let detached = layout != .oldEmbedded && !pending
    let prefix = Data("d12:auto_managedi0e11:file-format22:libtorrent resume file".utf8)
    let hash = Data("9:info-hash20:".utf8)
    let embedded = Data("4:info".utf8) + info
    var preferred = prefix
    if layout == .currentEmbedded { preferred += embedded }
    if layout != .v2Only && layout != .pendingV2Only { preferred += hash + v1 }
    preferred += Data("10:info-hash232:".utf8) + v2
    if !pending { preferred += Data("12:mapped_filesl1:xe".utf8) }
    preferred += Data("6:pausedi1ee".utf8)
    var original = prefix
    if layout == .oldEmbedded { original += embedded }
    original += hash + v1
    if layout == .pendingV2Only { original += Data("10:info-hash232:".utf8) + v2 }
    original += Data("6:pausedi0ee".utf8)
    let resumes = [
      old: original, current: preferred,
      other: prefix + hash + Data("aaaaaaaaaaaaaaaaaaaa6:pausedi0ee".utf8),
    ]
    let source: ProfileStore.ImportSource
    if sqlite {
      let db = root.appending(component: "torrents.db")
      let rows = try ids.enumerated().map { index, id in
        let data = try #require(resumes[id])
        let torrent = id == old && detached ? "X'\(hex(metadata))'" : "NULL"
        return "('\(id)',\(index),X'\(hex(data))',\(torrent))"
      }
      let task = Process()
      task.executableURL = URL(filePath: "/usr/bin/sqlite3")
      task.arguments = [
        db.path(percentEncoded: false),
        """
        CREATE TABLE meta(name TEXT,value BLOB);
        INSERT INTO meta VALUES('version',10);
        CREATE TABLE torrents(torrent_id TEXT,queue_position INTEGER,libtorrent_resume_data BLOB,metadata BLOB);
        INSERT INTO torrents VALUES \(rows.joined(separator: ","));
        """,
      ]
      try task.run()
      task.waitUntilExit()
      try #require(task.terminationStatus == 0)
      source = .sqlite(db)
    } else {
      for (id, resume) in resumes {
        try resume.write(to: root.appending(component: id + ".fastresume"))
      }
      try Data([1]).write(to: root.appending(component: "notes.fastresume"))
      if detached { try metadata.write(to: root.appending(component: old + ".torrent")) }
      try Data(ids.joined(separator: "\n").utf8).write(to: root.appending(component: "queue"))
      source = .legacy(root)
    }
    let archive = root.appending(component: "archive")
    let store = ProfileStore(archive)
    let input = ProfileInput(source: source, configuration: nil)
    let before = try input.snapshot()
    if conflict {
      await #expect(throws: ProfileStore.Failure.invalidRecord) {
        _ = try await store.importCopy(source)
      }
      #expect(!files.fileExists(atPath: archive.path(percentEncoded: false)))
    } else {
      let unsupported = try await store.importCopy(source)
      #expect(!unsupported.contains("mapped_files"))
      let profile = try await store.load()
      #expect(profile.queue.map(\.id) == [current, other])
      #expect(profile.queue.first?.resume == preferred)
      let hasMetadata = !pending && layout != .currentEmbedded
      #expect(profile.queue.first?.metadata == (hasMetadata ? metadata : nil))
      #expect(before.matches(profile))
      var changed = profile
      changed.queue.reverse()
      #expect(!before.matches(changed))
      changed = profile
      changed.queue[0].resume = try #require(resumes[old])
      #expect(!before.matches(changed))
      changed = profile
      changed.queue[0].metadata = hasMetadata ? nil : metadata
      #expect(!before.matches(changed))
      changed = profile
      changed.queue.removeLast()
      #expect(!before.matches(changed))
      let report = try await MigrationVerifier().verify(input)
      #expect(report.contains("2 torrents    1 stopped    \(pending ? 2 : 1) pending metadata"))
    }
    #expect(try input.snapshot() == before)
  }
}
