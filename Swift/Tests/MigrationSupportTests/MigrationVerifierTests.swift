import Foundation
import ProbeSupport
import Testing
import TorrentEngine

@testable import MigrationSupport
@testable import TorrentCore

@Suite("Offline profile verification", .timeLimit(.minutes(1)))
struct MigrationVerifierTests {
  @Test("Verify a transfer, a pending magnet and private settings", arguments: [false, true])
  func copiedLibrary(sqlite: Bool) async throws {
    try await VerificationFixture().run(sqlite: sqlite)
  }

  @Test("Report skipped settings separately from same-named SQLite extensions")
  func skippedSettings() async throws {
    try await VerificationFixture().run(sqlite: true, extended: true)
  }

  @Test("A failed import never reports success or discloses a source value")
  func rejected() async throws {
    try await VerificationFixture().run(sqlite: false, extra: "17:qBt-sslPrivateKey6:secret")
  }

  @Test("Mapped files must not yield a partial success")
  func mapped() async throws {
    try await VerificationFixture().run(sqlite: false, extra: "12:mapped_filesl6:secrete")
  }

  @Test(
    "Check partial file selection independently of the saved checkpoint", arguments: [true, false])
  func verifySelection(partial: Bool) async throws {
    let selection = partial ? "13:file_priorityli7ee" : ""
    let resume = Data(
      "d11:file-format22:libtorrent resume file\(selection)9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi1ee"
        .utf8)
    let record = LibraryProfile.Record(
      id: String(repeating: "61", count: 20), resume: resume,
      imported: ImportedTorrent(stopped: true))
    let original = LibraryProfile(queue: [record])
    var first = TorrentFile(index: 0, path: "first", size: 2)
    first.priority = partial ? .maximum : .normal
    let verifier = MigrationVerifier()
    for priority in [FilePriority.normal, .ignored] {
      var second = TorrentFile(index: 1, path: "second", size: 2)
      second.priority = priority
      let item = TorrentSnapshot(
        id: TorrentID(1), hashes: InfoHashes(v1: Data(repeating: 97, count: 20), v2: nil),
        isStopped: true, state: .checking, files: [first, second])
      let snapshot = SessionSnapshot(torrents: [item])
      var saved = original
      saved.queue[0].policy = ResumePolicy(item)
      saved.queue[0].originalResume = resume
      if priority == (partial ? .ignored : .normal) {
        #expect(try await verifier.compare(original, saved: saved, snapshot: snapshot) == 0)
      } else {
        await #expect(throws: VerificationFailure.self) {
          try await verifier.compare(original, saved: saved, snapshot: snapshot)
        }
      }
    }
  }

  @Test("Detect policy drift, lost settings and replaced progress even when counts match")
  func drift() async throws {
    let resume = Data(
      "d11:file-format22:libtorrent resume file9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi1ee".utf8)
    let record = LibraryProfile.Record(
      id: String(repeating: "61", count: 20), resume: resume,
      imported: ImportedTorrent(stopped: true))
    let original = LibraryProfile(settings: ["limit": "4"], queue: [record])
    let item = TorrentSnapshot(
      id: TorrentID(1), hashes: InfoHashes(v1: Data(repeating: 97, count: 20), v2: nil),
      isStopped: true, state: .fetchingMetadata, files: [])
    let snapshot = SessionSnapshot(torrents: [item])
    var saved = original
    saved.queue[0].policy = ResumePolicy(item)
    saved.queue[0].originalResume = resume
    let verifier = MigrationVerifier()
    #expect(try await verifier.compare(original, saved: saved, snapshot: snapshot) == 0)
    var changed = item
    changed.downloadLimit = 10
    let badSnapshot = SessionSnapshot(torrents: [changed])
    await #expect(throws: VerificationFailure.self) {
      try await verifier.compare(original, saved: saved, snapshot: badSnapshot)
    }
    var missing = saved
    missing.settings = [:]
    await #expect(throws: VerificationFailure.self) {
      try await verifier.compare(original, saved: missing, snapshot: snapshot)
    }
    saved.queue[0].originalResume = Data([0])
    await #expect(throws: VerificationFailure.self) {
      try await verifier.compare(original, saved: saved, snapshot: snapshot)
    }
  }
}

private actor VerificationFixture {
  // Retain the serial executor until all fixture and SQLite operations finish.
  private let queue = DispatchSerialQueue(label: "MigrationSupportTests.fixture")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe queue.asUnownedSerialExecutor()
  }
  private let root = URL.temporaryDirectory.appending(component: "secret-" + UUID().uuidString)
  private let files = FileManager.default

  func run(sqlite: Bool, extra: String = "", extended: Bool = false) async throws {
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let fixture = Fixture(pieceCount: 2)
    let hash = try #require(TorrentIdentity(metadata: fixture.metadata).v1)
    let id = hex(hash)
    let other = String(repeating: "61", count: 20)
    let prefix = "d12:auto_managedi0e11:file-format22:libtorrent resume file12:file-versioni1e"
    let pending = Data((prefix + "9:info-hash20:aaaaaaaaaaaaaaaaaaaa6:pausedi0ee").utf8)
    let transfer =
      Data((prefix + "13:file_priorityli6ee9:info-hash20:").utf8) + hash
      + Data("6:pausedi1e6:pieces2:".utf8) + Data([1, 0])
    var settings = #"""
      [BitTorrent]
      Session\Tags=unused
      Session\Port=45555
      Session\SSL\Port=45556
      Session\QueueingSystemEnabled=true
      Session\StartPaused=false
      [AddNewTorrentDialog]
      RememberLastSavePath=true
      [Core]
      AutoDeleteAddedTorrentFile=Always
      [Preferences]
      General\DeleteTorrentsFilesAsDefault=true
      General\Locale=en
      [secret]
      private=secret
      """#
    if extended {
      settings +=
        "\n" + #"""
          [Application]
          FileLogger\Path=secret
          [GUI]
          StartUpWindowState=secret
          Qt6\TransferList\HeaderState=secret
          Qt6\secret=secret
          [RSS]
          AutoDownloader\SmartEpisodeFilter=secret
          [Network]
          Cookies=secret
          [Preferences]
          WebUI\Password_PBKDF2=secret
          """#
    }
    try Data(settings.utf8).write(to: root.appending(component: "qBittorrent.ini"))
    var args = ["--config", root.path(percentEncoded: false)]
    if sqlite {
      let database = root.appending(component: "torrents.db")
      try makeDatabase(
        database,
        sql: """
          CREATE TABLE meta(name TEXT,value BLOB);
          INSERT INTO meta VALUES ('version',10);
          CREATE TABLE torrents(torrent_id BLOB,queue_position INTEGER,category TEXT,tags TEXT,
          libtorrent_resume_data BLOB,metadata BLOB,stopped INTEGER);
          INSERT INTO torrents VALUES ('\(id)',2,'secret','secret',
            X'\(hex(transfer + Data("17:upload_rate_limiti123ee".utf8)))',X'\(hex(fixture.metadata))',0);
          INSERT INTO torrents VALUES ('\(other)',1,'','',X'\(hex(pending))',NULL,1);
          """)
      if extended {
        try makeDatabase(
          database,
          sql: #"ALTER TABLE torrents ADD COLUMN "GUI/StartUpWindowState" TEXT DEFAULT 'secret'"#)
      }
      args += ["--sqlite", database.path(percentEncoded: false)]
    } else {
      let resume =
        transfer
        + Data(
          ("12:qBt-category6:secret8:qBt-tagsl6:secrete" + extra
            + "17:upload_rate_limiti123ee").utf8)
      try resume.write(to: root.appending(component: id + ".fastresume"))
      try fixture.metadata.write(to: root.appending(component: id + ".torrent"))
      try pending.write(to: root.appending(component: other + ".fastresume"))
      try Data(other.utf8).write(to: root.appending(component: "queue"))
      args += ["--legacy", root.path(percentEncoded: false)]
    }
    let original = try contents()
    let result = await MigrationCommand.run(args)
    #expect(try contents() == original)
    #expect(!result.message.contains("secret"))
    #expect(!result.message.contains(id))
    #expect(!result.message.contains(other))
    #expect(!result.message.contains("payload.bin"))
    if extra.isEmpty {
      #expect(result.status == 0)
      #expect(result.message.contains("PASS"))
      #expect(result.message.contains("2 torrents"))
      #expect(result.message.contains("1 stopped"))
      #expect(result.message.contains("1 pending"))
      #expect(result.message.contains("Recorded complete pieces  1"))
      if extended {
        #expect(result.message.contains("Skipped settings  8    Unrecognized torrent fields  1"))
        #expect(result.message.contains("Deferred  3    Phase 5  1    Phase 6  1    Phase 7  1"))
        #expect(
          result.message.contains(
            "Intentionally excluded  2    Obsolete Qt state  1    Unknown settings  2"))
        #expect(!result.message.contains("StartUpWindowState"))
        #expect(!result.message.contains("Cookies"))
      } else {
        #expect(result.message.contains("Unsupported fields  1"))
        #expect(result.message.contains("Unknown settings  1"))
      }
      #expect(
        result.message.contains("Categories  1    Tags  2    Settings  8 (verified after restart)"))
      #expect(!result.message.contains("45555"))
      #expect(!result.message.contains("Always"))
    } else {
      #expect(result.status == 1)
      #expect(result.message.contains("FAIL"))
      if extra.contains("mapped_files") {
        #expect(result.message.contains("path mapping"))
      }
    }
  }

  private func contents() throws -> [String: Data] {
    var result: [String: Data] = [:]
    for name in try files.contentsOfDirectory(atPath: root.path(percentEncoded: false)) {
      result[name] = try Data(contentsOf: root.appending(component: name))
    }
    return result
  }

  private func hex(_ data: Data) -> String {
    data.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
  }

  private func makeDatabase(_ url: URL, sql: String) throws {
    let task = Process()
    task.executableURL = URL(filePath: "/usr/bin/sqlite3")
    task.arguments = [url.path(percentEncoded: false), sql]
    try task.run()
    task.waitUntilExit()
    try #require(task.terminationStatus == 0)
  }
}
