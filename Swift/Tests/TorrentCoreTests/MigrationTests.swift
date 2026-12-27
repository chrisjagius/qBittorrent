import CryptoKit
import Foundation
import Testing

@testable import TorrentCore

struct MigrationTests {
  private let id = String(repeating: "61", count: 20)
  private func temporaryCopy() throws -> URL {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func sqlite(_ destination: URL, sql: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [destination.path(percentEncoded: false), sql]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
  }

  @Test("Import only Qt resume filenames alongside AppleDouble and unrelated files")
  func legacyFilenames() async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let key = String(repeating: "6A", count: 20)
    let resume = Data("d9:info-hash20:jjjjjjjjjjjjjjjjjjjje".utf8)
    try resume.write(to: root.appending(component: key + ".fastresume"))
    let unrelated = [
      "._" + key, "." + key, "notes", String(repeating: "z", count: 40),
      String(key.dropLast()), key + "0",
    ]
    for stem in unrelated {
      try Data([0]).write(to: root.appending(component: stem + ".fastresume"))
    }
    let store = ProfileStore(root.appending(component: "archive"))
    _ = try await store.importCopy(.legacy(root))
    let profile = try await store.load()
    #expect(profile.queue.map(\.id) == [key.lowercased()])
    #expect(profile.queue.first?.resume == resume)
    for stem in unrelated {
      #expect(try Data(contentsOf: root.appending(component: stem + ".fastresume")) == Data([0]))
    }
  }

  @Test(
    "Reject a pending SQLite transaction without changing the copy",
    arguments: ["-wal", "-journal"])
  func pendingTransaction(_ suffix: String) async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appending(component: "copy.db")
    try sqlite(
      db,
      sql: """
        CREATE TABLE meta(name TEXT,value BLOB);
        INSERT INTO meta VALUES ('version',10);
        CREATE TABLE torrents(torrent_id BLOB,queue_position INTEGER,libtorrent_resume_data BLOB);
        """)
    let original = try Data(contentsOf: db)
    let sidecar = root.appending(component: "copy.db" + suffix)
    let pending = Data("pending".utf8)
    try pending.write(to: sidecar)
    let target = root.appending(component: "archive")
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await ProfileStore(target).importCopy(.sqlite(db))
    }
    #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    #expect(try Data(contentsOf: db) == original)
    #expect(try Data(contentsOf: sidecar) == pending)
  }

  @Test func futureVersion() async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appending(component: "copy.db")
    try sqlite(
      db,
      sql: """
        CREATE TABLE meta (name TEXT,value BLOB);
        INSERT INTO meta VALUES ('version', 11);
        CREATE TABLE torrents(torrent_id BLOB,queue_position INTEGER,libtorrent_resume_data BLOB);
        """)
    let target = root.appending(component: "archive")
    await #expect(throws: ProfileStore.Failure.unsupportedVersion) {
      _ = try await ProfileStore(target).importCopy(.sqlite(db))
    }
    #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
  }

  @Test(arguments: [
    "d9:info-hash20:12345678901234567890e",
    "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi+1ee",
    "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi01ee",
    "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa12:mapped_filesi1ee",
    "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa17:qBt-sslPrivateKey1:xe",
    "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi1e6:pausedi0ee",
  ])
  func invalidRecords(_ value: String) async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let resume = root.appending(component: id + ".fastresume")
    try Data(value.utf8).write(to: resume)
    let target = root.appending(component: "archive")
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await ProfileStore(target).importCopy(.legacy(root))
    }
    #expect(try Data(contentsOf: resume) == Data(value.utf8))
    #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
  }
}

extension MigrationTests {
  private func hex(_ bytes: Data) -> String {
    bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
  }

  @Test func sameTransferInBothBackends() async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let info =
      Data("d6:lengthi1e4:name1:x12:piece lengthi16384e6:pieces20:".utf8)
      + Data(Insecure.SHA1.hash(data: Data([65]))) + Data("7:privatei1ee".utf8)
    let metadata = Data("d4:info".utf8) + info + Data("e".utf8)
    let digest = Data(Insecure.SHA1.hash(data: info))
    let id = hex(digest)
    let prefix =
      Data(
        "d12:auto_managedi0e11:file-format22:libtorrent resume file12:file-versioni1e9:info-hash20:"
          .utf8)
      + digest + Data("6:pausedi1e".utf8)
    let suffix = Data("9:save_path7:fixturee".utf8)
    let extensions = [
      "qBt-category": "4:work", "qBt-tags": "l3:one3:twoe", "qBt-name": "6:書類",
      "qBt-comment": "4:note", "qBt-savePath": "4:dest", "qBt-downloadPath": "4:temp",
      "qBt-contentLayout": "8:Original", "qBt-ratioLimit": "i1234e", "qBt-seedingTimeLimit": "i30e",
      "qBt-inactiveSeedingTimeLimit": "i11e", "qBt-shareLimitsMode": "8:MatchAll",
      "qBt-shareLimitAction": "4:Stop", "qBt-firstLastPiecePriority": "i1e",
      "qBt-seedStatus": "i1e",
      "qBt-stopCondition": "12:FilesChecked", "qBt-sslCertificate": "4:cert",
      "qBt-sslDhParams": "2:dh",
      "qBt-future": "d1:xi1ee",
    ]
    let extras = extensions.sorted { $0.key < $1.key }.map {
      "\($0.key.utf8.count):\($0.key)\($0.value)"
    }.joined()
    let legacyResume = prefix + Data(extras.utf8) + suffix
    let dbResume = prefix + suffix
    let file = root.appending(component: id + ".fastresume")
    let torrent = root.appending(component: id + ".torrent")
    try legacyResume.write(to: file)
    try metadata.write(to: torrent)
    let db = root.appending(component: "copy.db")
    try sqlite(
      db,
      sql: """
        CREATE TABLE meta(id INTEGER PRIMARY KEY,name TEXT,value BLOB);
        INSERT INTO meta VALUES(1,'version',10);
        CREATE TABLE torrents(
          id INTEGER PRIMARY KEY,torrent_id BLOB,queue_position INTEGER,name TEXT,category TEXT,
          tags TEXT,comment TEXT,target_save_path TEXT,download_path TEXT,content_layout TEXT,
          ratio_limit INTEGER,seeding_time_limit INTEGER,inactive_seeding_time_limit INTEGER,
          share_limits_mode TEXT,share_limit_action TEXT,has_outer_pieces_priority INTEGER,
          has_seed_status INTEGER,operating_mode TEXT,stopped INTEGER,stop_condition TEXT,
          ssl_certificate TEXT,ssl_private_key TEXT,ssl_dh_params TEXT,
          libtorrent_resume_data BLOB,metadata BLOB,future BLOB
        );
        INSERT INTO torrents VALUES (
          1,'\(id)',3,'書類','work','one,two','note','dest','temp','Original',1234,30,11,
          'MatchAll','Stop',1,1,'AutoManaged',1,'FilesChecked','cert','','dh',
          X'\(hex(dbResume))',X'\(hex(metadata))',X'00ff'
        );
        """)
    let before = try Data(contentsOf: db)
    let expected = ImportedTorrent(
      stopped: true, name: "書類", comment: "note", targetSavePath: "dest", downloadPath: "temp",
      contentLayout: "Original", ratioLimit: 1.234, seedingTimeLimit: 30,
      inactiveSeedingTimeLimit: 11,
      shareLimitsMode: "MatchAll", shareLimitAction: "Stop", firstLastPiecePriority: true,
      hasFinishedStatus: true, operatingMode: "AutoManaged", stopCondition: "FilesChecked",
      certificate: Data("cert".utf8), dhParameters: Data("dh".utf8))
    for sqlite in [false, true] {
      let target = root.appending(component: sqlite ? "sqlite.plist" : "legacy.plist")
      let report = try await ProfileStore(target).importCopy(sqlite ? .sqlite(db) : .legacy(root))
      #expect(report == [sqlite ? "future" : "qBt-future"])
      let profile = try await ProfileStore(target).load()
      let transfer = try #require(profile.queue.first)
      #expect(transfer.id == id)
      #expect(transfer.imported == expected)
      #expect(transfer.category == "work")
      #expect(transfer.tags == ["one", "two"])
      #expect(transfer.metadata == metadata)
      #expect(transfer.resume == (sqlite ? dbResume : legacyResume))
      if sqlite {
        #expect(transfer.fields["queue_position"] == Data("3".utf8))
        #expect(transfer.fields["future"] == Data([0, 255]))
        #expect(transfer.fields["ssl_private_key"] == Data())
      } else {
        #expect(transfer.fields == extensions.mapValues { Data($0.utf8) })
      }
    }
    #expect(try Data(contentsOf: db) == before)
    #expect(try Data(contentsOf: file) == legacyResume)
    #expect(try Data(contentsOf: torrent) == metadata)
    // Refuse inconsistent metadata, even if the record and its filename agree.
    try Data("d4:infodee".utf8).write(to: torrent)
    let rejected = root.appending(component: "rejected")
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await ProfileStore(rejected).importCopy(.legacy(root))
    }
    #expect(!FileManager.default.fileExists(atPath: rejected.path(percentEncoded: false)))
  }

  @Test func olderLayoutAndV2Queue() async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    var ids: [String] = []
    for byte in 65...67 {
      let digest = Data(repeating: UInt8(byte), count: 32)
      let id = hex(digest.prefix(20))
      ids.append(id)
      let data =
        Data("d12:auto_managedi1e9:info-hash20:".utf8) + Data(repeating: 0, count: 20)
        + Data("10:info-hash232:".utf8) + digest
        + Data(
          "12:mapped_filesl0:1:xe6:pausedi1e17:qBt-hasRootFolderi1e14:qBt-ratioLimit4:0.7515:stop_when_readyi1ee"
            .utf8)
      try data.write(to: root.appending(component: id + ".fastresume"))
    }
    try Data("  \(ids[2]) \r\n".utf8).write(to: root.appending(component: "queue"))
    let target = root.appending(component: "archive")
    let report = try await ProfileStore(target).importCopy(.legacy(root))
    #expect(report == ["mapped_files"])
    let profile = try await ProfileStore(target).load()
    #expect(profile.queue.map(\.id) == Array(ids.reversed()))
    let settings = try #require(profile.queue.first?.imported)
    #expect(settings.stopped == false)
    #expect(settings.requiresPathMapping)
    #expect(settings.contentLayout == "Original")
    #expect(settings.stopCondition == "FilesChecked")
    #expect(settings.ratioLimit == 0.75)
    #expect(settings.usesAutomaticManagement)
  }
}

extension MigrationTests {
  @Test(arguments: [1, 7, 9, 10])
  func oldDatabaseDefaultsAndOrder(_ version: Int) async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appending(component: "copy.db")
    let digests = ["a", "b", "c"].map { String(repeating: $0, count: 20) }
    let ids = digests.map { hex(Data($0.utf8)) }
    let rows = ids.enumerated().map { index, id in
      let digest = digests[index]
      let key = index == 0 ? 2 : 1
      return "('\(id)',\(key),CAST('d9:info-hash20:\(digest)e' AS BLOB),NULL)"
    }
    try sqlite(
      db,
      sql: """
        CREATE TABLE meta(name TEXT,value BLOB);
        INSERT INTO meta VALUES ('version',\(version));
        CREATE TABLE torrents(torrent_id BLOB,queue_position INTEGER,libtorrent_resume_data BLOB,ssl_private_key TEXT);
        INSERT INTO torrents VALUES \(rows.joined(separator:","));
        """)
    let before = try Data(contentsOf: db)
    let output = root.appending(component: "archive")
    let report = try await ProfileStore(output).importCopy(.sqlite(db))
    #expect(report.isEmpty)
    let profile = try await ProfileStore(output).load()
    #expect(profile.queue.map(\.id) == [ids[1], ids[2], ids[0]])
    #expect(profile.queue.allSatisfy { $0.imported == ImportedTorrent() })
    #expect(try Data(contentsOf: db) == before)

    // A late unsupported secret must abort publication of every earlier row.
    try sqlite(
      db, sql: "UPDATE torrents SET ssl_private_key = 'unsupported' WHERE queue_position = 2")
    let rejected = root.appending(component: "rejected")
    let updated = try Data(contentsOf: db)
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await ProfileStore(rejected).importCopy(.sqlite(db))
    }
    #expect(!FileManager.default.fileExists(atPath: rejected.path(percentEncoded: false)))
    #expect(try Data(contentsOf: db) == updated)
  }
}

extension MigrationTests {
  @Test func databaseEmptyMetadataIsPendingMagnet() async throws {
    let root = try temporaryCopy()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appending(component: "copy.db")
    let id = String(repeating: "61", count: 20)
    try sqlite(
      db,
      sql: """
        CREATE TABLE meta(name TEXT,value BLOB);
        INSERT INTO meta VALUES ('version',10);
        CREATE TABLE torrents(torrent_id BLOB,queue_position INTEGER,libtorrent_resume_data BLOB,metadata BLOB);
        INSERT INTO torrents VALUES ('\(id)',0,CAST('d9:info-hash20:aaaaaaaaaaaaaaaaaaaae' AS BLOB),x'');
        """)
    let store = ProfileStore(root.appending(component: "archive"))
    _ = try await store.importCopy(.sqlite(db))
    let profile = try await store.load()
    #expect(profile.queue.first?.metadata == nil)
  }
}
