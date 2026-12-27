import Foundation
import Testing

@testable import MigrationSupport
@testable import TorrentCore

struct ProfileInputTests {
  private let id = String(repeating: "ab", count: 20)

  private func withCopy(_ test: (URL) throws -> Void) throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try test(root)
  }

  @Test("Fingerprint only Qt record files, including orphaned metadata")
  func legacyFilenames() throws {
    try withCopy { root in
      let input = ProfileInput(source: .legacy(root), configuration: nil)
      try Data([1]).write(to: root.appending(component: id + ".fastresume"))
      let orphan = root.appending(component: String(repeating: "cd", count: 20) + ".torrent")
      try Data([2]).write(to: orphan)
      let before = try input.snapshot()
      #expect(before.recordIDs == [id])
      #expect(before.fileCount == 2)
      for suffix in [".torrent", ".fastresume"] {
        for stem in ["._" + id, "." + id, "notes", String(repeating: "z", count: 40)] {
          try Data([3]).write(to: root.appending(component: stem + suffix))
        }
      }
      #expect(try input.snapshot() == before)
      try Data([4]).write(to: orphan)
      #expect(try input.snapshot() != before)
    }
  }

  @Test func legacyFilesAndSettings() throws {
    try withCopy { root in
      let input = ProfileInput(source: .legacy(root), configuration: root)
      let resume = root.appending(component: id.uppercased() + ".fastresume")
      let queue = root.appending(component: "queue")
      let metadata = root.appending(component: id.uppercased() + ".torrent")
      let settings = root.appending(component: "qBittorrent_new.ini")
      try Data([1]).write(to: resume)
      try Data(id.utf8).write(to: queue)
      try Data([2]).write(to: settings)
      try Data("{}".utf8).write(to: root.appending(component: "categories.json"))
      let baseline = try input.snapshot()
      #expect(baseline.fileCount == 4)
      #expect(baseline.recordIDs == [id])
      var record = LibraryProfile.Record(id: id, resume: Data([1]))
      #expect(baseline.matches(.init(queue: [record])))
      #expect(!baseline.matches(.init(queue: [record, record])))
      #expect(!baseline.matches(.init()))
      try Data([0]).write(to: root.appending(component: "unrelated"))
      #expect(try input.snapshot() == baseline)
      try Data([3]).write(to: metadata)
      #expect(try input.snapshot() != baseline)
      #expect(try !input.snapshot().matches(.init(queue: [record])))
      record.metadata = Data([3])
      #expect(try input.snapshot().matches(.init(queue: [record])))
      try FileManager.default.removeItem(at: metadata)
      #expect(try input.snapshot() == baseline)
      try Data([4]).write(to: settings)
      #expect(try input.snapshot() != baseline)
      try Data([2]).write(to: settings)
      try Data([5]).write(to: resume)
      #expect(try input.snapshot() != baseline)
      #expect(try !input.snapshot().matches(.init(queue: [.init(id: id, resume: Data([1]))])))
    }
  }

  @Test func emptyInputs() throws {
    try withCopy { root in
      #expect(throws: ProfileInput.Failure.emptyProfile) {
        try ProfileInput(source: .legacy(root), configuration: nil).snapshot()
      }
      try Data([1]).write(to: root.appending(component: id + ".fastresume"))
      #expect(throws: ProfileInput.Failure.emptyConfiguration) {
        try ProfileInput(source: .legacy(root), configuration: root).snapshot()
      }
    }
  }

  @Test(arguments: [true, false]) func rejectLinks(symbolic: Bool) throws {
    try withCopy { root in
      let file = root.appending(component: "target")
      let link = root.appending(component: id + ".fastresume")
      try Data([1]).write(to: file)
      if symbolic {
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
      } else {
        try FileManager.default.linkItem(at: file, to: link)
      }
      #expect(throws: ProfileInput.Failure.unsafePath) {
        try ProfileInput(source: .legacy(root), configuration: nil).snapshot()
      }
    }
  }

  private func sqlite(_ database: URL, sql: String) throws {
    let task = Process()
    task.executableURL = URL(filePath: "/usr/bin/sqlite3")
    task.arguments = [database.path(percentEncoded: false), sql]
    try task.run()
    task.waitUntilExit()
    try #require(task.terminationStatus == 0)
  }

  @Test(arguments: [true, false]) func queueOrder(database: Bool) throws {
    try withCopy { root in
      let first = LibraryProfile.Record(id: String(repeating: "cd", count: 20), resume: Data([1]))
      let second = LibraryProfile.Record(id: id, resume: Data([2]))
      let source: ProfileStore.ImportSource
      if database {
        let file = root.appending(component: "copy.db")
        try sqlite(
          file,
          sql: """
            CREATE TABLE torrents(torrent_id TEXT, queue_position INTEGER, libtorrent_resume_data BLOB);
            INSERT INTO torrents VALUES('\(second.id)',2,x'02'),('\(first.id)',1,x'01');
            """)
        source = .sqlite(file)
      } else {
        for record in [first, second] {
          try record.resume.write(to: root.appending(component: record.id + ".fastresume"))
        }
        let queue = "unknown\n \(first.id.uppercased()) \r\n\(first.id)\n\n\(second.id)"
        try Data(queue.utf8).write(to: root.appending(component: "queue"))
        source = .legacy(root)
      }
      let snapshot = try ProfileInput(source: source, configuration: nil).snapshot()
      #expect(snapshot.matches(.init(queue: [first, second])))
      #expect(!snapshot.matches(.init(queue: [second, first])))
    }
  }

  @Test("Check category and tags against the original Qt fields", arguments: [false, true])
  func labels(database: Bool) async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = String(repeating: "61", count: 20)
    let source: ProfileStore.ImportSource
    if database {
      let file = root.appending(component: "copy.db")
      try sqlite(
        file,
        sql: """
          CREATE TABLE meta(name TEXT,value BLOB);
          INSERT INTO meta VALUES ('version',10);
          CREATE TABLE torrents(torrent_id TEXT, queue_position INTEGER, libtorrent_resume_data BLOB,
            category TEXT, tags TEXT, stopped INTEGER);
          INSERT INTO torrents VALUES('\(key)',1,CAST('d9:info-hash20:aaaaaaaaaaaaaaaaaaaae' AS BLOB),
            '書類','one,two',1);
          """)
      source = .sqlite(file)
    } else {
      let resume = "d9:info-hash20:aaaaaaaaaaaaaaaaaaaa12:qBt-category6:書類8:qBt-tagsl3:one3:twoee"
      try Data(resume.utf8).write(to: root.appending(component: key + ".fastresume"))
      source = .legacy(root)
    }
    let before = try ProfileInput(source: source, configuration: nil).snapshot()
    let store = ProfileStore(root.appending(component: "result"))
    _ = try await store.importCopy(source)
    var profile = try await store.load()
    try #require(before.matches(profile))
    profile.queue[0].category = ""
    #expect(!before.matches(profile))
    profile.queue[0].category = "書類"
    profile.queue[0].tags = ["two"]
    #expect(!before.matches(profile))
    if database {
      profile.queue[0].tags = ["one", "two"]
      profile.queue[0].imported?.stopped = false
      #expect(!before.matches(profile))
    }
  }

  @Test func databaseIdentifiersAndSidecars() throws {
    try withCopy { root in
      let database = root.appending(component: "test #1?.db")
      try sqlite(
        database,
        sql: """
          CREATE TABLE torrents(torrent_id BLOB, queue_position INTEGER, libtorrent_resume_data BLOB, metadata BLOB);
          INSERT INTO torrents VALUES(CAST('\(id.uppercased())' AS BLOB), 1, x'ff', x'00');
          """)
      let input = ProfileInput(source: .sqlite(database), configuration: nil)
      let source = try Data(contentsOf: database)
      let before = try input.snapshot()
      #expect(before.fileCount == 1)
      #expect(before.recordIDs == [id])
      var record = LibraryProfile.Record(id: id, metadata: Data([0]), resume: Data([255]))
      #expect(before.matches(.init(queue: [record])))
      record.resume = Data([254])
      #expect(!before.matches(.init(queue: [record])))
      record.resume = Data([255])
      record.metadata = nil
      #expect(!before.matches(.init(queue: [record])))
      for suffix in ["-wal", "-journal"] {
        let sidecar = root.appending(component: database.lastPathComponent + suffix)
        try Data([0]).write(to: sidecar)
        #expect(throws: ProfileInput.Failure.pendingTransaction) { try input.snapshot() }
        try FileManager.default.removeItem(at: sidecar)
      }
      #expect(try Data(contentsOf: database) == source)
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)) == [
          database.lastPathComponent
        ])
      try sqlite(database, sql: "PRAGMA user_version = 1")
      #expect(try input.snapshot() != before)
      try sqlite(database, sql: "UPDATE torrents SET metadata = x''")
      #expect(try input.snapshot().matches(.init(queue: [record])))
      try sqlite(database, sql: "INSERT INTO torrents VALUES('\(id)', 2, x'ff', NULL)")
      #expect(throws: ProfileInput.Failure.invalidRecordID) { try input.snapshot() }
      try sqlite(
        database, sql: "DELETE FROM torrents; INSERT INTO torrents VALUES(NULL, 1, x'ff', NULL)")
      #expect(throws: ProfileInput.Failure.invalidRecordID) { try input.snapshot() }
    }
  }
}
